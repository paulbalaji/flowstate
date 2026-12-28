import AppKit
import CoreImage
import Grain
import Flowstate
import Metal
import SwiftUI

// Render the real SwiftUI workspace in an isolated window. Never capture the
// desktop or read the user's catalogue, memory cards or installed presets.
@main @MainActor
enum Screenshots {
    static func main() async {
        reportCrashesHere()
        do { try await capture() }
        catch {
            FileHandle.standardError.write(Data("Capture failed: \(error.localizedDescription)\n".utf8))
            exit(1)
        }
    }

    // cacheDisplay omits CAMetalLayer contents. Composite those same textures
    // into the offscreen bitmap only in this tool. No screen recording needed.
    private static func includePhotos(_ view: NSView, in bitmap: NSBitmapImageRep) throws {
        // Virtual CI hosts can still check the workspace layout.
        guard MTLCreateSystemDefaultDevice() != nil else {
            print("SKIP photo composition without a Metal device")
            return
        }
        guard let context = NSGraphicsContext(bitmapImageRep: bitmap)?.cgContext,
              let space = CGColorSpace(name: CGColorSpace.sRGB) else { throw Failure("No photo context.") }
        let ci = CIContext()
        func draw(_ child: NSView) throws {
            if let surface = child as? PhotoSurface {
                guard let frame = try surface.captureTexture(),
                      let source = CIImage(mtlTexture: frame, options: [.colorSpace: space]) else {
                    throw Failure("Photo is not ready.")
                }
                let upright = source.transformed(by: CGAffineTransform(translationX: 0, y: source.extent.height).scaledBy(x: 1, y: -1))
                guard let image = ci.createCGImage(upright, from: upright.extent) else { throw Failure("No photo.") }
                let rect = child.convert(child.bounds, to: nil)
                context.draw(image, in: rect)
            }
            for subview in child.subviews { try draw(subview) }
        }
        try draw(view)
    }

    private static func photosReady(_ view: NSView) throws -> Bool {
        guard MTLCreateSystemDefaultDevice() != nil else { return true }
        if let surface = view as? PhotoSurface, try surface.captureTexture() == nil { return false }
        return try view.subviews.allSatisfy { try photosReady($0) }
    }

    private static func capture() async throws {
        guard CommandLine.arguments.count > 2 else { throw Failure("Expected output directory and sample photos.") }
        let directory = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
        let files = FileManager.default
        try files.createDirectory(at: directory, withIntermediateDirectories: true)
        let scratch = files.temporaryDirectory.appending(path: UUID().uuidString)
        try files.createDirectory(at: scratch, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: scratch) }
        let catalogue = try Catalogue.project(scratch.appending(path: "Glacier.flowstate"), cache: scratch, create: true)
        let engine = Imaging(previews: catalogue.previews)
        for (index, path) in CommandLine.arguments.dropFirst(2).enumerated() {
            let url = URL(fileURLWithPath: path)
            let original = try await engine.ingest(url)
            // Refer to the cached preview under a fictional path. Keep body serials out of the inspector.
            let record = try JSONSerialization.jsonObject(with: JSONEncoder().encode(original))
            guard var fields = record as? [String: Any] else { throw Failure("Invalid photo record.") }
            fields["url"] = URL(filePath: "/Pictures/Glacier/Day \(index / 4 + 1)", directoryHint: .isDirectory)
                .appending(path: url.lastPathComponent, directoryHint: .notDirectory).absoluteString
            fields["exif"] = nil
            fields["photographer"] = "National Park Service"
            var photo = try JSONDecoder().decode(Photo.self, from: JSONSerialization.data(withJSONObject: fields))
            photo.rating = [5, 3, 4, 0, 5, 4][index % 6]
            photo.flag = photo.rating >= 4 ? .pick : .none
            photo.albums = photo.flag == .pick ? ["Glacier", "Selects"] : ["Glacier"]
            if index == 0 {
                photo.edits.exposure = 0.20
                photo.edits.contrast = 1.05
                var basic = BasicEdits()
                basic.highlights = -32
                basic.shadows = 24
                photo.edits.basic = basic
            }
            try catalogue.save([photo])
        }
        _ = NSApplication.shared
        if let device = MTLCreateSystemDefaultDevice() {
            NSLog("Offscreen capture on %@. Compositing prepared textures without presenting drawables.", device.name)
        } else {
            NSLog("No Metal device. Capturing the workspace layout only.")
        }
        for name in ["develop", "library"] {
            let view = try previewWorkspace(catalogue: catalogue, develop: name == "develop")
            let size = CGSize(width: 1320, height: 830)
            let host = NSHostingView(rootView: view.environment(\.colorScheme, .dark).environment(\.controlActiveState, .key))
            let window = ActiveWindow(contentRect: CGRect(origin: .zero, size: size),
                                      styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
            window.titlebarAppearsTransparent = true
            window.titleVisibility = .hidden
            window.appearance = NSAppearance(named: .darkAqua)
            window.contentView = host
            NSLog("Laying out %@", name)
            window.layoutIfNeeded()
            try await Task.sleep(for: .seconds(2))
            host.layoutSubtreeIfNeeded()
            // A slow machine may still be building its Metal pipelines.
            let started = ContinuousClock.now
            while try !photosReady(host), ContinuousClock.now - started < .seconds(30) {
                try await Task.sleep(for: .milliseconds(100))
                host.layoutSubtreeIfNeeded()
            }
            NSLog("Waited %@ more for the photo", "\(ContinuousClock.now - started)")
            // With the window's own buttons.
            guard let frame = host.superview, let bitmap = frame.bitmapImageRepForCachingDisplay(in: frame.bounds) else { throw Failure("No bitmap.") }
            NSLog("Capturing %@", name)
            frame.cacheDisplay(in: frame.bounds, to: bitmap)
            try includePhotos(host, in: bitmap)
            guard let bytes = bitmap.representation(using: .jpeg, properties: [.compressionFactor: 0.94]) else { throw Failure("Cannot encode screenshot.") }
            try bytes.write(to: directory.appending(path: name + ".jpg"), options: .atomic)
            print("Captured \(name) \(bitmap.pixelsWide) × \(bitmap.pixelsHigh)")
        }
    }
}

/// Never in front, but drawn like the window that is in use.
private final class ActiveWindow: NSWindow {
    override var isKeyWindow: Bool { true }
    override var isMainWindow: Bool { true }
}
