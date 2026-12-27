import AppKit

/// Cursors that the tools on the photo share.
@MainActor enum ToolCursor {
    // macOS 14 has no public cursors for turning or for the diagonals.
    static let turn = symbol("arrow.trianglehead.2.clockwise.rotate.90", or: "arrow.clockwise")
    static let falling = symbol("arrow.up.left.and.arrow.down.right", or: "arrow.up.left")
    static let rising = symbol("arrow.up.right.and.arrow.down.left", or: "arrow.up.right")

    private static func symbol(_ name: String, or older: String) -> NSCursor {
        let image = NSImage(size: NSSize(width: 22, height: 22), flipped: false) { rect in
            guard let symbol = NSImage(systemSymbolName: name, accessibilityDescription: nil)
                    ?? NSImage(systemSymbolName: older, accessibilityDescription: nil) else { return false }
            for (colour, weight) in [(NSColor.white, NSFont.Weight.black), (.black, .medium)] {
                let style = NSImage.SymbolConfiguration(pointSize: 13, weight: weight).applying(.init(paletteColors: [colour]))
                guard let drawn = symbol.withSymbolConfiguration(style) else { continue }
                drawn.draw(at: NSPoint(x: rect.midX - drawn.size.width / 2, y: rect.midY - drawn.size.height / 2),
                           from: .zero, operation: .sourceOver, fraction: 1)
            }
            return true
        }
        return NSCursor(image: image, hotSpot: NSPoint(x: 11, y: 11))
    }
}
