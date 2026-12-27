import SwiftUI

// A nonactivating loupe leaves culling and Develop shortcuts in the workspace.
@MainActor @Observable
final class SecondaryPreview: NSObject, NSWindowDelegate {
    private(set) var panel: NSPanel?

    func toggle(_ lib: Library) {
        lib.heldPanel = nil
        if let panel { panel.close(); return }
        guard let main = NSApp.mainWindow else { return }
        let other = NSScreen.screens.first { $0 != main.screen }
        let size = NSSize(width: 640, height: 420)
        let window = NSPanel(contentRect: NSRect(origin: .zero, size: size),
                             styleMask: [.titled, .closable, .resizable, .nonactivatingPanel],
                             backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.title = "flowstate · Secondary Display"
        window.appearance = NSAppearance(named: .darkAqua)
        window.backgroundColor = .black
        window.minSize = NSSize(width: 240, height: 160)
        window.contentView = NSHostingView(rootView: Loupe(lib: lib))
        window.delegate = self
        if let other {
            window.setFrame(other.visibleFrame, display: false)
        } else {
            window.setFrameTopLeftPoint(NSPoint(x: main.frame.maxX - size.width - 16, y: main.frame.maxY - 32))
        }
        panel = window
        if ProcessInfo.processInfo.environment["FLOWSTATE_BACKGROUND"] != nil { window.orderBack(nil) }
        else { window.orderFront(nil) }
    }

    func windowWillClose(_ notification: Notification) { panel = nil }

    private struct Loupe: View {
        let lib: Library

        var body: some View {
            ZStack {
                Color.black
                if let photo = lib.active {
                    FrameView(engine: lib.viewer, photo: lib.cropPreview(photo), edge: 2048,
                              originalRevision: lib.revision(for: photo), before: lib.before,
                              stepping: lib.stepping && !lib.develop, openingIn: lib.develop ? nil : lib, scrubbing: lib.drafting,
                              preview: lib.previewEdits(for: photo))
                        .overlay(alignment: .bottom) { EngineNote(lib: lib) }
                }
            }
        }
    }
}
