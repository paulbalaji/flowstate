import Foundation
import Grain
import ImageIO
import UniformTypeIdentifiers

extension Checks {
    @MainActor static func lookupChecks(_ root: URL) async throws {
        let catalogue = try Catalogue.fixture(at: root.appending(path: "Lookup"))
        let engine = Imaging(previews: catalogue.previews)
        let journal = Catalogue.Journal(catalogue)
        func picture(_ name: String, variant: Int) throws -> URL {
            let url = root.appending(path: name)
            let ctx = CGContext(data: nil, width: 600, height: 400, bitsPerComponent: 8, bytesPerRow: 0,
                                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
            for y in 0..<10 {
                for x in 0..<12 {
                    let value = (x * 3 + y * 5 + x * y) % 13
                    let grey = CGFloat(variant == 2 ? 12 - value : value) / 12
                    ctx.setFillColor(gray: grey, alpha: 1)
                    ctx.fill(CGRect(x: x * 50 + variant, y: y * 40, width: 50, height: 40))
                }
            }
            let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil)!
            CGImageDestinationAddImage(dest, ctx.makeImage()!, nil)
            guard CGImageDestinationFinalize(dest) else { throw Failure("Cannot create lookup fixture.") }
            return url
        }
        let a = try await engine.ingest(picture("Burst 1.jpg", variant: 0))
        let b = try await engine.ingest(picture("Burst 2.jpg", variant: 1))
        let other = try await engine.ingest(picture("Other.jpg", variant: 2))
        var copy = a.copyVersion()
        copy.edits.crop = .square
        copy.edits.exposure = -0.5
        try catalogue.save([a, b, other, copy])
        var settings = ExportOptions()
        settings.longEdge = 150
        settings.quality = 0.6
        func export(_ photo: Photo, name: String, record: Bool) async throws -> URL {
            settings.prefix = name
            let plan = try settings.plan([photo])[0]
            let result = try await engine.deliver(plan, folder: root, options: settings, journal: record ? journal : nil)
            guard let url = result.written.first else { throw Failure("Missing export. \(result.failed)") }
            return url
        }
        let small = try await export(a, name: "Website", record: false)
        let content = try await journal.findOriginal(small, in: catalogue.load(), engine: engine)
        try expect(content.matches.map(\.photo.id) == [a.id, b.id] && content.matches.allSatisfy { !$0.exact && $0.record == nil },
                   "a small unrecorded export offers both burst frames without assigning an edit")
        let none = try await journal.findOriginal(other.url, in: [a, b], engine: engine)
        try expect(none.matches.isEmpty, "a different picture gives no match")
        settings.longEdge = 320
        let full = try await export(copy, name: "Print", record: true)
        settings.longEdge = 110
        let web = try await export(copy, name: "Message", record: false)
        let saved = copy.edits
        copy.edits = Edits()
        try catalogue.save([copy])
        let next = try Catalogue.fixture(at: root.appending(path: "Lookup"))
        let photos = try next.load()
        for (url, exact) in [(full, true), (web, false)] {
            let results = try await Catalogue.Journal(next).findOriginal(url, in: photos, engine: engine)
            guard results.matches.count == 1, let hit = results.matches.first, let receipt = hit.record else {
                throw Failure("Expected one recorded version")
            }
            try expect(results.image?.width == (exact ? 320 : 110), "show the dropped crop at its own size, exact = \(exact)")
            try expect(try hit.photo.id == copy.id && hit.photo.edits == copy.edits && receipt.edits == saved &&
                       hit.exact == exact && receipt.photo.filename == full.lastPathComponent &&
                       receipt.photo.bytes == Data(contentsOf: full).count, "recover the exported crop, exact = \(exact)")
        }
    }
}
