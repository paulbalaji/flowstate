import AppKit
@testable import Flowstate
import Foundation
import Grain
import SwiftUI

/// A picture of one colour, so that everything else in a drawing is a mark.
@MainActor func plainPicture(_ width: Int, _ height: Int, white: CGFloat) throws -> Data { try plainPicture(width, height, colour: NSColor(deviceWhite: white, alpha: 1)) }

@MainActor func plainPicture(_ width: Int, _ height: Int, colour: NSColor, middle: NSColor? = nil) throws -> Data {
    guard let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
                                        isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
          let context = NSGraphicsContext(bitmapImageRep: bitmap)?.cgContext else { throw Failure("No picture") }
    context.setFillColor(colour.cgColor)
    context.fill(CGRect(x: 0, y: 0, width: width, height: height))
    if let middle {
        context.setFillColor(middle.cgColor)
        context.fill(CGRect(x: width / 3, y: height / 3, width: width / 3, height: height / 3))
    }
    guard let jpeg = bitmap.representation(using: .jpeg, properties: [.compressionFactor: 1]) else { throw Failure("No JPEG") }
    return jpeg
}

/// A view as drawn, two pixels per point, from the top left.
@MainActor struct Drawing {
    let width: Int, height: Int
    private(set) var pixels: [UInt8]

    init(_ view: some View, on backdrop: Color = .well) throws {
        let renderer = ImageRenderer(content: view.background(backdrop).environment(\.colorScheme, .dark).modifier(ChosenAppearance()))
        renderer.scale = 2
        // Draw the view straight into the bytes we sample. A missing
        // snapshot must not look like ink with a contrast of 1 to 1.
        var result: Drawing?
        renderer.render(rasterizationScale: 2) { size, draw in
            result = try? Drawing(width: Int(ceil(size.width * 2)), height: Int(ceil(size.height * 2))) { context in
                // Keep fractional heights aligned to the top of the bitmap.
                context.translateBy(x: 0, y: ceil(size.height * 2) - size.height * 2)
                context.scaleBy(x: 2, y: 2)
                draw(context)
            }
        }
        guard let result else { throw Failure("Nothing was drawn") }
        self = result
    }

    init(_ image: CGImage) throws {
        try self.init(width: image.width, height: image.height) {
            $0.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        }
    }

    private init(width: Int, height: Int, draw: (CGContext) -> Void) throws {
        guard let space = CGColorSpace(name: CGColorSpace.sRGB) else { throw Failure("No sRGB") }
        (self.width, self.height) = (width, height)
        pixels = [UInt8](repeating: 0, count: width * height * 4)
        try pixels.withUnsafeMutableBytes { bytes in
            guard let context = CGContext(data: bytes.baseAddress, width: width, height: height, bitsPerComponent: 8,
                                          bytesPerRow: width * 4, space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
            else { throw Failure("No drawing") }
            draw(context)
        }
    }

    /// The place, in points, of every pixel that passes.
    func box(where passes: (Int) -> Bool) -> CGRect? {
        var left = width, right = -1, top = height, bottom = -1
        for y in 0..<height { for x in 0..<width where passes((y * width + x) * 4) {
            (left, right, top, bottom) = (min(left, x), max(right, x), min(top, y), max(bottom, y))
        } }
        return right < 0 ? nil : CGRect(x: left, y: top, width: right - left + 1, height: bottom - top + 1).applying(CGAffineTransform(scaleX: 0.5, y: 0.5))
    }

    func changes(from other: Drawing) throws -> CGRect? {
        guard width == other.width, height == other.height else { throw Failure("A mark changes the size of the cell") }
        return pixels.withUnsafeBufferPointer { a in other.pixels.withUnsafeBufferPointer { b in
            box { i in abs(Int(a[i]) - Int(b[i])) > 12 || abs(Int(a[i + 1]) - Int(b[i + 1])) > 12 || abs(Int(a[i + 2]) - Int(b[i + 2])) > 12 }
        } }
    }

    private static let linear = (0...255).map { code -> Double in
        let value = Double(code) / 255
        return value <= 0.04045 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4)
    }

    /// How coloured a place is on average: the strongest channel less the weakest, of 255.
    func colour(in place: CGRect) -> Double {
        var sum = 0, count = 0
        for y in max(0, Int(place.minY * 2))..<min(height, Int(place.maxY * 2)) { for x in max(0, Int(place.minX * 2))..<min(width, Int(place.maxX * 2)) {
            let pixel = pixels[(y * width + x) * 4..<(y * width + x) * 4 + 3]
            sum += Int(pixel.max()!) - Int(pixel.min()!)
            count += 1
        } }
        return Double(sum) / Double(max(1, count))
    }

    func luminance(_ i: Int) -> Double {
        0.2126 * Self.linear[Int(pixels[i])] + 0.7152 * Self.linear[Int(pixels[i + 1])] + 0.0722 * Self.linear[Int(pixels[i + 2])]
    }

    /// The contrast of the strongest ink that passes against the most common colour in the place. Its corner would not do: that can be
    /// the smooth edge of a rounded photo. Light from a photo spreads over many greys, so near ones count together, or flat ink wins.
    /// `everywhere` is for words that lie on uneven light: it takes the worst place around them.
    func contrast(in place: CGRect, everywhere: Bool = false, _ passes: (Int) -> Bool = { _ in true }) -> Double {
        var count = [Int: [Int: Int]](), inks = Set<Int>()
        for y in max(0, Int(place.minY * 2))..<min(height, Int(place.maxY * 2)) { for x in max(0, Int(place.minX * 2))..<min(width, Int(place.maxX * 2)) {
            let i = (y * width + x) * 4, colour = colour(i)
            count[colour & 0xF0F0F0, default: [:]][colour, default: 0] += 1
            if passes(i) { inks.insert(colour) }
        } }
        guard let near = count.values.max(by: { $0.values.reduce(0, +) < $1.values.reduce(0, +) }),
              let behind = near.max(by: { $0.value < $1.value })?.key else { return 1 }
        guard let ink = inks.max(by: { Self.contrast($0, behind) < Self.contrast($1, behind) }) else { return 1 }
        guard everywhere else { return Self.contrast(ink, behind) }
        // A caret can stand at the start.
        return (Int(place.minX * 2) + 4..<Int(place.maxX * 2)).map { Self.contrast(ink, colour((Int(place.minY * 2) * width + $0) * 4)) }.min() ?? 1
    }

    func colour(_ i: Int) -> Int { Int(pixels[i]) << 16 | Int(pixels[i + 1]) << 8 | Int(pixels[i + 2]) }

    static func contrast(_ a: Int, _ b: Int) -> Double {
        func light(_ rgb: Int) -> Double { 0.2126 * linear[rgb >> 16] + 0.7152 * linear[rgb >> 8 & 255] + 0.0722 * linear[rgb & 255] + 0.05 }
        return max(light(a), light(b)) / min(light(a), light(b))
    }

    func red(_ i: Int) -> Bool { Int(pixels[i]) - Int(pixels[i + 1]) > 80 && pixels[i] > 200 }
}

@MainActor private func photoStack(_ id: UUID, _ shot: Int) throws -> Photo.Stack {
    try JSONDecoder().decode(Photo.Stack.self, from: Data("{\"id\":\"\(id.uuidString)\",\"shot\":\(shot)}".utf8))
}

/// Every mark is found by what changes on screen when only that mark comes or goes.
@MainActor func checkMarkCorners(_ root: URL) throws -> Bool {
    let folder = root.appending(path: "Corners")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
    let shapes: [(String, Int, Int)] = [("tall 1:3", 200, 600), ("upright", 400, 600), ("square", 500, 500), ("level", 600, 400),
                                        ("wide 2:1", 600, 300), ("wide 3:1", 600, 200), ("wide 6:1", 1200, 200)]
    let dummy = try workspacePhoto(folder.appending(path: "other.jpg"), bytes: Data([9]))
    var tops = [Photo](), all = [dummy]
    for (k, shape) in shapes.enumerated() {
        let bytes = try plainPicture(shape.1, shape.2, white: k % 2 == 0 ? 1 : 0.5), id = UUID()
        for shot in 1...3 {
            let url = folder.appending(path: "\(k)-\(shot).jpg"), data = bytes + Data([UInt8(k), UInt8(shot)])
            try data.write(to: url)
            var photo = try workspacePhoto(url, bytes: data, width: shape.1, height: shape.2)
            photo.stack = try photoStack(id, shot)
            if shot == 1 { tops.append(photo) }
            all.append(photo)
        }
    }
    let project = try Project.fixture(at: folder.appending(path: "Project"))
    try project.save(all)
    let lib = try Library(project: project)
    let workspace = Workspace(lib: lib, projects: Projects(library: lib), canvasShade: .constant(Style.canvasShade))
    func calm() { lib.current = dummy.id; lib.selected = [] }
    for photo in tops {
        Task { _ = try? await lib.viewer.thumbnail(photo) }
        try waitFor("No thumbnail of \(photo.name)") { lib.viewer.cachedPreview(photo, edge: 640) != nil }
    }
    calm()
    let strips: [CGFloat] = [50, 60, 76, 110], grids: [CGFloat] = [130, 330]
    let places = strips.map { ("filmstrip \(Int($0))", $0, true) } + grids.map { ("grid \(Int($0))", $0, false) }
    func draw(_ photo: Photo, _ side: CGFloat, strip: Bool, on backdrop: Color = .well) throws -> Drawing {
        let grid = WorkspaceLayout.Grid(width: side + 10, preferred: side)
        return strip ? try Drawing(workspace.interactiveTile(photo) { workspace.stripCell(photo, number: 42, side: side) } count: { workspace.stripCount(photo, side: side) }, on: backdrop)
            : try Drawing(workspace.interactiveTile(photo) { workspace.tile(photo, grid: grid).frame(width: side) } count: { workspace.gridCount(photo, grid: grid) }, on: backdrop)
    }
    func exporting(_ photo: Photo, _ side: CGFloat, _ mark: ExportMark?) throws -> Drawing {
        try Drawing(FilmstripCell(engine: lib.viewer, photo: photo, issue: nil, number: 42, current: false, selected: false, side: side, originalRevision: 0, export: mark))
    }
    var touching = [String]()
    for (k, shape) in shapes.enumerated() {
        for (place, side, strip) in places {
            let what = "\(place), \(shape.0)"
            var plain = tops[k]
            plain.stack = nil
            let bare = try draw(plain, side, strip: strip)
            func mark(_ name: String, _ drawing: Drawing) throws -> (String, CGRect) {
                guard let box = try drawing.changes(from: bare) else { throw Failure("No \(name) in \(what)") }
                return (name, box)
            }
            var picked = plain
            picked.flag = .pick
            let flag = try mark("flag", draw(picked, side, strip: strip))
            lib.showOriginalIssues([plain.url: .offline])
            let warning = try mark("warning", draw(plain, side, strip: strip))
            lib.showOriginalIssues([:])
            let closed = try mark("stack count", draw(tops[k], side, strip: strip))
            lib.toggleStack(tops[k].id)
            calm()
            guard lib.stack(tops[k].id)?.expanded == true else { throw Failure("The stack does not open") }
            let open = try mark("open stack count", draw(tops[k], side, strip: strip))
            lib.current = tops[k].id
            lib.toggleStack(tops[k].id)
            calm()
            var copy = plain
            copy.virtualCopy = "Proof"
            let fold = try mark("virtual copy", draw(copy, side, strip: strip))
            var pairs = [(flag, warning), (flag, closed), (flag, open), (flag, fold), (warning, closed), (warning, open), (warning, fold)]
            if strip {
                let quiet = try exporting(plain, side, nil)
                guard let middle = try exporting(plain, side, .unfinished).changes(from: quiet) else { throw Failure("No export mark in \(what)") }
                pairs += [(flag, ("export mark", middle)), (warning, ("export mark", middle))]
            }
            for (a, b) in pairs where a.1.insetBy(dx: -0.5, dy: -0.5).intersects(b.1.insetBy(dx: -0.5, dy: -0.5)) {
                touching.append("\(a.0) and \(b.0) in \(what)")
            }
            // Flag top left, warning top right, the others bottom left. Where there is room the flag lies on the photo's own corner.
            guard !touching.isEmpty || flag.1.maxX < warning.1.minX && closed.1.minY >= flag.1.maxY && fold.1.minY >= flag.1.maxY
                && closed.1.minX < warning.1.minX else {
                throw Failure("A mark is in another corner in \(what)")
            }
            if (0.6...1.6).contains(Double(shape.1) / Double(shape.2)), let picture = bare.box(where: { $0 < bare.width * 8 * Int(side * 0.7) && bare.luminance($0) > (k % 2 == 0 ? 0.9 : 0.2) }) {
                let corner = CGRect(origin: picture.origin, size: CGSize(width: 21, height: 21))
                guard corner.insetBy(dx: -0.5, dy: -0.5).contains(flag.1) else {
                    throw Failure("The flag is at \(flag.1.origin) and the photo at \(picture.origin) in \(what)")
                }
            }
        }
    }
    guard touching.isEmpty else { throw Failure("Marks touch: " + touching.joined(separator: "; ")) }

    // On white, mid grey and black, without a plate. A rejected photo is dim and lets through some of what is behind it, its mark is not.
    let greys = try [("white", 1.0), ("grey", 0.5), ("black", 0.0)].map { name, white in
        let data = try plainPicture(600, 400, white: white), url = folder.appending(path: name + ".jpg")
        try data.write(to: url)
        let photo = try workspacePhoto(url, bytes: data, width: 600, height: 400)
        Task { _ = try? await lib.viewer.thumbnail(photo) }
        try waitFor("No thumbnail on \(name)") { lib.viewer.cachedPreview(photo, edge: 640) != nil }
        return (name, photo)
    }
    try inEveryAppearance { appearance in
        var weak = [String]()
        // The darkest and the lightest that sg_shell_light and sg_glow_light draw.
        let backdrops: [Color] = switch appearance {
        case .dark: [.well]
        case .islands: [.panel]
        case .shell: [Color(white: 39 / 255), Color(white: 46 / 255)]
        case .glow: [Color(white: 17 / 255), Color(white: 50 / 255)]
        }
        for (name, plain) in greys { for (place, side, strip) in places {
            var photo = plain
            let marks = strip ? FilmstripCell.marks(photo, side: side) : PhotoMarks.grid(photo, frame: CGSize(width: side - 12, height: side * 0.72 - 5), surface: .well)
            let inset = strip ? CGPoint(x: FilmstripCell.inset(side), y: FilmstripCell.inset(side)) : CGPoint(x: 6, y: 5)
            // Only the symbol can supply the ink. The rounded corner of
            // a grey thumbnail alone can exceed 3:1 against the selection.
            let plate = CGRect(x: inset.x + marks.places.flag.x + marks.inset, y: inset.y + marks.places.flag.y + marks.inset,
                               width: marks.symbol, height: marks.symbol)
            for (state, current, selected) in [("neither", false, false), ("selected", false, true), ("current", true, true)] {
                for flag in [Flag.pick, .reject] {
                    photo.flag = flag
                    calm()
                    if selected { lib.selected = [photo.id] }
                    if current { lib.current = photo.id }
                    for backdrop in backdrops {
                        let drawing = try draw(photo, side, strip: strip, on: backdrop), found = drawing.contrast(in: plate)
                        if found < 3 { weak.append(String(format: "On \(name) in \(place), \(state), a \(flag) has %.1f to 1", found)) }
                        // Red only says it again, where it can be read.
                        let red = drawing.contrast(in: plate) { drawing.red($0) }
                        if name == "black", (red > 1) != (flag == .reject) { weak.append("On black in \(place) a \(flag) has the wrong colour") }
                    }
                }
            }
        } }
        guard weak.isEmpty else { throw Failure(weak.joined(separator: "\n")) }
    }

    // In Try the words at the bottom right leave the other corners alone, with captions and without.
    calm()
    lib.selected = [tops[3].id, tops[4].id, tops[5].id]
    lib.tryPreset()
    guard let trial = lib.presetTrial else { throw Failure("Try does not open") }
    for captions in [true, false] {
        if !captions { for _ in 0..<2 { lib.send(.gridStyle) } }
        for (i, item) in trial.items.enumerated() {
            for side in grids {
                func tile() throws -> Drawing { try Drawing(workspace.trialTile(trial, index: i, grid: WorkspaceLayout.Grid(width: side + 10, preferred: side), height: 800).frame(width: side)) }
                let what = "Try, grid \(Int(side)), \(item.name), \(captions ? "with" : "without") captions", ready = try tile()
                trial.toggle(item.id)
                guard let words = try tile().changes(from: ready) else { throw Failure("Nothing says that a photo is left out in \(what)") }
                trial.toggle(item.id)
                let marks = PhotoMarks.grid(item, frame: CGSize(width: side - 12, height: side * 0.72 - 5), surface: .well), bottom = 5 + marks.frame.height - marks.places.lift
                let flag = CGRect(x: 6 + marks.places.flag.x, y: 5 + marks.places.flag.y, width: marks.height, height: marks.height)
                // The stack symbol and one figure.
                let count = CGRect(x: 6, y: bottom - 24, width: marks.places.smallCount ? 22 : 30, height: 24)
                guard words.maxY <= bottom + 0.5, !words.intersects(flag), !words.intersects(count) else { throw Failure("The words at \(words) lie on the flag or the stack count in \(what)") }
            }
        }
    }
    lib.send(.gridStyle)
    lib.cancelPresentation()

    // Waiting is a dark plate on a dim photo, not exported a light plate on a normal one. That holds without colour.
    var photo = tops[3]
    photo.stack = nil
    for side in strips {
        func plate(_ mark: ExportMark) throws -> Double {
            let marks = FilmstripCell.marks(photo, side: side), drawing = try exporting(photo, side, mark)
            let x = side / 2 - marks.height / 2 + 1, y = FilmstripCell.inset(side) + marks.places.centreTop + 1
            return drawing.luminance((Int(y * 2) * drawing.width + Int(x * 2)) * 4)
        }
        let waiting = try plate(.waiting), failed = try plate(.unfinished)
        guard (failed + 0.05) / (waiting + 0.05) >= 3 else { throw Failure(String(format: "Not exported looks like waiting: %.2f and %.2f at \(side)", failed, waiting)) }
    }
    return true
}

/// The mouse on the count in the filmstrip and in Grid, in the first window and in the smallest one.
@MainActor func checkStackCount(_ root: URL) throws -> Bool {
    guard hasSession else { return false }
    let folder = root.resolvingSymlinksInPath().appending(path: "Stack count")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
    let first = folder.appending(path: "first.jpg")
    try workspaceJPEG().write(to: first)
    var others = [Photo]()
    for (name, width, height) in [("level", 600, 400), ("wide", 1200, 200)] {
        let id = UUID()
        for shot in 1...3 {
            let url = folder.appending(path: "\(name)-\(shot).jpg"), data = try plainPicture(width, height, white: 0.6) + Data([UInt8(shot)])
            try data.write(to: url)
            var photo = try workspacePhoto(url, bytes: data, width: width, height: height)
            photo.stack = try photoStack(id, shot)
            photo.flag = .pick
            photo.rating = shot == 1 ? 1 : 0
            others.append(photo)
        }
    }
    let stage = try Stage(folder.appending(path: "Project"), photo: first, others: others), lib = stage.lib, window = stage.window
    defer { stage.close() }
    /// Two clicks at the same place soon after each other are a double-click, which opens the photo.
    func single() throws {
        window.passDoubleClickTime()
        guard !lib.loupe else { throw Failure("A click on the count opens the photo in Loupe") }
    }
    for size in [WorkspaceLayout.defaultSize, WorkspaceLayout.minimum] {
        window.setContentSize(size)
        try nextTurn("The window did not change size")
        for name in ["level-1.jpg", "wide-1.jpg"] {
            guard let photo = lib.visible.first(where: { $0.name == name }) else { throw Failure("\(name) is not shown") }
            func element(_ label: @escaping (String) -> Bool) throws -> CGRect {
                var found = CGRect.zero
                try waitFor("Nothing like that on screen for \(name) at \(size): \(stage.spoken.labels)") {
                    found = (stage.spoken.all().first { label(stage.spoken.label($0)) }.flatMap { stage.spoken.read($0, "accessibilityFrame") as? NSValue })?.rectValue ?? .zero
                    return found.width > 0
                }
                return window.convertFromScreen(found)
            }
            /// In the filmstrip VoiceOver finds the count, so the click goes where it says.
            func inFilmstrip() throws -> CGPoint {
                let cell = try element { $0.hasPrefix("Frame ") && $0.contains(name) }
                guard let count = stage.spoken.all().filter({ stage.spoken.label($0).hasSuffix(", shot 1 of 3") })
                    .compactMap({ (stage.spoken.read($0, "accessibilityFrame") as? NSValue)?.rectValue }).map({ window.convertFromScreen($0) })
                    .first(where: { cell.contains(CGPoint(x: $0.midX, y: $0.midY)) }) else { throw Failure("No count on \(name) in the filmstrip at \(size)") }
                guard count.midX < cell.midX, count.midY < cell.midY else { throw Failure("The count of \(name) is at \(count) in \(cell), not at the bottom left") }
                return CGPoint(x: count.midX, y: count.midY)
            }
            func inGrid() throws -> CGPoint {
                let tile = try element { $0.hasPrefix(name + " · ") }, grid = PhotoMarks.grid(photo, frame: CGSize(width: tile.width - 12, height: tile.height - 28), surface: .well)
                return CGPoint(x: tile.minX + 6 + 9, y: tile.minY + 23 + grid.places.lift + (grid.places.smallCount ? 5 : 12))
            }
            /// After a filter, a stack or a selection the photos still move for a moment. macOS 15 takes the longest.
            func settled(_ place: () throws -> CGPoint) throws -> CGPoint {
                var last = try place()
                try waitFor("\(name) keeps moving") {
                    try nextTurn("The window did not go on")
                    let now = try place()
                    defer { last = now }
                    return now == last
                }
                return last
            }
            for (place, count) in [("the filmstrip", inFilmstrip), ("Grid", inGrid)] {
                for opens in [true, false] {
                    try single()
                    try window.click(settled(count))
                    try waitFor("A click on the count in \(place) does not \(opens ? "open" : "close") \(name) at \(size), \(stage.state)") { lib.stack(photo.id)?.expanded == opens }
                }
                // Twice in quick succession opens and closes it, and nothing else happens.
                try single()
                let point = try settled(count)
                let before = (lib.current, lib.selected), shown = lib.visible.map(\.id)
                try window.click(point)
                guard lib.stack(photo.id)?.expanded == true else { throw Failure("The first click of a double-click in \(place) does not open \(name)") }
                try window.click(point, count: 2)
                guard !lib.loupe else { throw Failure("A double-click on the count in \(place) opens \(name) in Loupe") }
                try waitFor("The second click of a double-click in \(place) does not close \(name) at \(size)") { lib.stack(photo.id)?.expanded == false }
                try single()
                guard before == (lib.current, lib.selected), shown == lib.visible.map(\.id) else { throw Failure("A double-click on the count in \(place) selects something else") }
                // With shots filtered out the stack can't open. A click on the count then selects the photo.
                lib.filter = SavedFilter(name: "", stars: 1)
                try waitFor("The filter does not hide the other shots") { lib.visible.count == 2 && lib.stack(photo.id)?.partial == true }
                lib.select(lib.visible.first { $0.id != photo.id } ?? photo)
                try single()
                try window.click(settled(count))
                try waitFor("A click on the count in \(place) does not select \(name) while shots are filtered out") { lib.selected == [photo.id] }
                lib.filter = SavedFilter(name: "")
                try waitFor("The filter stays") { lib.visible.count == 3 }
            }
            // The flag beside it belongs to the photo.
            lib.select(lib.visible[0])
            try single()
            try window.click(settled {
                let cell = try element { $0.hasPrefix("Frame ") && $0.contains(name) }, marks = FilmstripCell.marks(photo, side: cell.width)
                return CGPoint(x: cell.minX + FilmstripCell.inset(cell.width) + marks.places.flag.x + 4, y: cell.maxY - FilmstripCell.inset(cell.width) - marks.places.flag.y - 4)
            })
            try waitFor("A click on the flag does not select the photo") { lib.current == photo.id }
            guard lib.stack(photo.id)?.expanded == false else { throw Failure("A click on the flag opens the stack") }
            // A double-click on the photo itself still opens it.
            try single()
            let middle = try settled {
                let tile = try element { $0.hasPrefix(name + " · ") }
                return CGPoint(x: tile.midX, y: tile.midY + 11)
            }
            try window.click(middle)
            try window.click(middle, count: 2)
            try waitFor("A double-click on \(name) in Grid does not open it") { lib.loupe && lib.current == photo.id }
            lib.send(.grid)
        }
    }
    // The number is gone from the filmstrip. VoiceOver and the status bar have it.
    guard let at = lib.visibleIndex(lib.current), stage.spoken.labels.contains(where: { $0.hasPrefix("Frame \(at + 1) · wide-1.jpg · Picked") }),
          stage.spoken.texts.contains(where: { $0.hasPrefix("\(at + 1) of \(lib.visible.count) ") }) else {
        throw Failure("Nothing says which photo this is: \(stage.spoken.labels.filter { $0.hasPrefix("Frame") }), \(lib.selectionSummary)")
    }
    return true
}
