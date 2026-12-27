// Draw the app icon at each macOS size. The small sizes have their own drawings.
// xcrun swift Scripts/icon.swift .build/flowstate.iconset
import AppKit

let drawings = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appending(path: "icon")
func render(_ pixels: Int) throws -> Data {
    let name = pixels <= 16 ? "icon-16" : pixels <= 32 ? "icon-32" : "icon"
    guard let drawing = NSImage(contentsOf: drawings.appending(path: name + ".svg")),
          let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels, bitsPerSample: 8,
                                        samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                                        bytesPerRow: 0, bitsPerPixel: 0)?.retagging(with: .sRGB),
          let context = NSGraphicsContext(bitmapImageRep: bitmap) else { throw CocoaError(.fileReadCorruptFile) }
    NSGraphicsContext.current = context
    let scale = CGFloat(pixels) / 1024
    context.cgContext.setShadow(offset: CGSize(width: 0, height: -11 * scale), blur: 22 * scale,
                                color: CGColor(gray: 0, alpha: 0.35))
    context.cgContext.beginTransparencyLayer(auxiliaryInfo: nil)
    drawing.draw(in: NSRect(x: 0, y: 0, width: pixels, height: pixels))
    context.cgContext.endTransparencyLayer()
    guard let png = bitmap.representation(using: .png, properties: [:]) else { throw CocoaError(.fileWriteUnknown) }
    return png
}

let folder = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
for size in [16, 32, 128, 256, 512] {
    for factor in 1...2 {
        try render(size * factor).write(to: folder.appending(path: "icon_\(size)x\(size)\(factor == 2 ? "@2x" : "").png"))
    }
}
