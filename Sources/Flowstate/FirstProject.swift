import Grain
import GrainZig
import SwiftUI

struct FirstProject: View {
    let projects: Projects
    let layout: sg_wall
    @ViewState private var dropping = false
    @ViewState private var mounted: URL?

    var body: some View {
        VStack(spacing: layout.spacing) {
            Button("New Project…") { projects.choose(create: true) }
                .buttonStyle(StudioButtonStyle(primary: true))
                .keyboardShortcut(.defaultAction)
                .frame(width: layout.picture_width, height: layout.picture_height)
                .background(Color(white: 30 / 255))
                .padding(8)
                .overlay { if dropping { RoundedRectangle(cornerRadius: 6).strokeBorder(Color.active, lineWidth: 1.5) } }
            Text("Create a project or drop photos, a folder or a card here.")
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .contentShape(Rectangle())
        .dropDestination(for: URL.self) { urls, _ in
            guard !projects.busy, !urls.isEmpty, urls.allSatisfy(\.isFileURL) else { return false }
            DispatchQueue.main.async { projects.choose(create: true, importing: urls) }
            return true
        } isTargeted: { dropping = $0 }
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
