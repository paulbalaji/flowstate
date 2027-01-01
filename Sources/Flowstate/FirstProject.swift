import Grain
import GrainZig
import SwiftUI

struct FirstProject: View {
    let projects: Projects
    let layout: sg_wall
    @ViewState private var mounted: URL?
    @ViewState private var hovering = false
    @FocusState private var focused: Bool

    var body: some View {
        let hint = "Create a project or drop photos, a folder or a card here."
        Button { projects.choose(create: true) } label: {
            VStack(spacing: layout.spacing) {
                HStack(spacing: 10) {
                    LogoMark(height: 24)
                    Wordmark(height: 22)
                }.foregroundStyle(Color.active).padding(.bottom, 2 * layout.spacing)
                FlatButtonBody(look: ControlLook(hovering: hovering, focused: focused), primary: true) {
                    Text("New Project…").font(.system(size: Style.body, weight: .medium)).padding(.horizontal, 11)
                }
                Text(hint)
                    .multilineTextAlignment(.center).padding(.horizontal, 8)
            }
            .frame(width: layout.picture_width, height: layout.picture_height)
            .modifier(PanelSurface(kind: .drop))
            .padding(8)
            .overlay { if projects.dropping { RoundedRectangle(cornerRadius: Style.plateRadius).strokeBorder(Color.active, lineWidth: 1.5) } }
            .contentShape(Rectangle())
        }
        .accessibilityLabel("New Project…").accessibilityHint(hint)
        .buttonStyle(.plain).keyboardShortcut(.defaultAction).focused($focused).onHover { hovering = $0 }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didMountNotification)) {
            mounted = $0.userInfo?[NSWorkspace.volumeURLUserInfoKey] as? URL
        }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didUnmountNotification)) {
            if mounted == $0.userInfo?[NSWorkspace.volumeURLUserInfoKey] as? URL { mounted = nil }
        }
        .task(id: mounted) {
            guard let mounted, let card = await CardImport.mountedCard(mounted),
                  !Task.isCancelled, !projects.busy, NSApp.modalWindow == nil else { return }
            projects.choose(create: true, importing: [card.appending(component: "DCIM", directoryHint: .isDirectory)])
        }
    }
}

/// The top and bottom bars accept the same drop as the tile.
struct FirstDrop: ViewModifier {
    let projects: Projects

    func body(content: Content) -> some View {
        if projects.library == nil && projects.list.records.isEmpty {
            content.dropDestination(for: URL.self) { urls, _ in
                guard !projects.busy, !urls.isEmpty, urls.allSatisfy(\.isFileURL) else { return false }
                DispatchQueue.main.async { projects.choose(create: true, importing: urls) }
                return true
            } isTargeted: { projects.dropping = $0 }
        } else { content }
    }
}

extension Projects {
    static var projectFolder: URL {
        let base = ProcessInfo.processInfo.environment["FLOWSTATE_HOME"] == nil ? FileManager.default.homeDirectoryForCurrentUser : home
        let pictures = base.appending(path: "Pictures", directoryHint: .isDirectory)
        let folder = pictures.appending(path: "flowstate", directoryHint: .isDirectory)
        // Don't follow a link into a folder that needs permission.
        for url in [pictures, folder] {
            var info = stat()
            if lstat(url.path, &info) == 0, info.st_mode & S_IFMT != S_IFDIR { return base }
        }
        do { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
        catch { return base }
        return FileManager.default.isWritableFile(atPath: folder.path) ? folder : base
    }

    static func suggestion(_ urls: [URL]) -> String {
        if let first = urls.first {
            let folder = first.hasDirectoryPath ? first : first.deletingLastPathComponent()
            let name = folder.lastPathComponent
            if !name.isEmpty, !name.hasPrefix("."), name != "/", name != "DCIM",
               urls.allSatisfy({ $0 == folder || $0.deletingLastPathComponent() == folder }) { return name }
        }
        return Date.now.formatted(.dateTime.month(.wide).year())
    }
}
