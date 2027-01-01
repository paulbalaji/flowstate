import AppKit
import Grain
import UniformTypeIdentifiers

enum Finder {
    static func reveal(_ file: URL) {
        Task.detached { NSWorkspace.shared.activateFileViewerSelecting([file]) }
    }

    static func show(_ folder: URL) {
        Task.detached { NSWorkspace.shared.open(folder) }
    }
}

extension ExportApp {
    init?(_ url: URL) {
        guard let identifier = Bundle(url: url)?.bundleIdentifier else { return nil }
        self.init(identifier: identifier, path: url.path)
    }

    var name: String { URL(fileURLWithPath: path).deletingPathExtension().lastPathComponent }

    var installed: URL? {
        let saved = URL(fileURLWithPath: path, isDirectory: true)
        if Bundle(url: saved)?.bundleIdentifier == identifier, FileManager.default.fileExists(atPath: path) { return saved }
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: identifier),
              Bundle(url: url)?.bundleIdentifier == identifier else { return nil }
        return url
    }

    @concurrent static func suggestions() async -> [Self] {
        var apps = recent
        if let url = jpegmini.installed, let app = Self(url), !apps.contains(where: { $0.identifier == app.identifier }) {
            apps.append(app)
        }
        return apps
    }

    static let jpegmini = Self(identifier: "com.beamr.jpegmini", path: "/Applications/JPEGmini Pro.app")

    static var recent: [Self] {
        UserDefaults.standard.data(forKey: "recentExportApps").flatMap { try? JSONDecoder().decode([Self].self, from: $0) } ?? []
    }

    @MainActor static func choose() throws -> Self? {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.application]
        panel.directoryURL = .applicationDirectory
        panel.prompt = "Choose"
        guard panel.runModal() == .OK, let url = panel.url else { return nil }
        guard let app = Self(url) else { throw Failure("Choose an application with a bundle identifier.") }
        return app
    }
}

extension AfterExport {
    var title: String {
        switch self {
        case .nothing: "Do nothing"
        case .finder: "Show in Finder"
        case .application(let app): "Open in \(app.name)"
        }
    }

    static var saved: Self {
        UserDefaults.standard.data(forKey: "afterExport").flatMap { try? JSONDecoder().decode(Self.self, from: $0) } ?? .nothing
    }

    func remember() {
        UserDefaults.standard.set(try? JSONEncoder().encode(self), forKey: "afterExport")
        if case .application(let app) = self {
            let apps = [app] + ExportApp.recent.filter { $0.identifier != app.identifier }.prefix(2)
            UserDefaults.standard.set(try? JSONEncoder().encode(apps), forKey: "recentExportApps")
        }
    }

    static let converted = "convertedExportActions"

    static func migrate() {
        let defaults = UserDefaults.standard
        guard !defaults.bool(forKey: converted) else { return }
        let app = ExportApp.jpegmini
        let action = Self.application(app.installed.flatMap(ExportApp.init) ?? app)
        if defaults.bool(forKey: "openExportsInJPEGmini"), defaults.data(forKey: "afterExport") == nil {
            action.remember()
        }
        defaults.removeObject(forKey: "openExportsInJPEGmini")

        // Update the two stored documents once. Keep the folder identity and any other settings intact.
        typealias Record = [String: Any]
        func convert(_ record: Record, _ key: String) throws -> Record {
            guard var options = record[key] as? Record, let enabled = options.removeValue(forKey: "jpegmini") as? Bool else { return record }
            if options["afterExport"] == nil {
                options["afterExport"] = try JSONSerialization.jsonObject(with: JSONEncoder().encode(enabled ? action : Self.nothing))
            }
            var result = record
            result[key] = options
            return result
        }
        do {
            if let data = defaults.data(forKey: "exportPresets"), let presets = try? JSONSerialization.jsonObject(with: data) as? [Record] {
                defaults.set(try JSONSerialization.data(withJSONObject: presets.map { try convert($0, "settings") }), forKey: "exportPresets")
            }
            if let data = defaults.data(forKey: "previousExport"), let previous = try? JSONSerialization.jsonObject(with: data) as? Record {
                defaults.set(try JSONSerialization.data(withJSONObject: convert(previous, "options")), forKey: "previousExport")
            }
            defaults.set(true, forKey: converted)
        } catch { return }
    }

    @concurrent func open(_ files: [RenderedFile]) async throws {
        guard self != .nothing, !files.isEmpty else { return }
        let urls = try files.map { file in
            try Task.checkCancellation()
            return try file.verifiedURL()
        }
        try Task.checkCancellation()
        switch self {
        case .nothing: return
        case .finder: NSWorkspace.shared.activateFileViewerSelecting(urls)
        case .application(let app):
            guard let application = app.installed else { throw Failure("Couldn’t find \(app.name).") }
            let configuration = NSWorkspace.OpenConfiguration()
            configuration.promptsUserIfNeeded = false
            try Task.checkCancellation()
            let receiver = try await NSWorkspace.shared.open(urls, withApplicationAt: application, configuration: configuration)
            guard receiver.bundleIdentifier == app.identifier else {
                throw Failure("macOS did not confirm delivery to \(app.name).")
            }
        }
    }
}
