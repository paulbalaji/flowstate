import Foundation
import Grain
import ImageIO

extension Checks {
    @MainActor static func publicationChecks(_ photo: Photo, engine: Imaging, root: URL) async throws {
        let files = FileManager.default
        let tool = "/usr/bin/hdiutil"
        guard files.isExecutableFile(atPath: tool) else {
            print("SKIPPED external drive checks because hdiutil is missing.")
            return
        }
        // A stalled disk image blocks every app that lists drives until the Mac restarts.
        let environment = ProcessInfo.processInfo.environment
        guard environment["CI"] != nil || environment["FLOWSTATE_TEST_DISKS"] != nil else {
            print("SKIPPED external drive checks outside CI. Set FLOWSTATE_TEST_DISKS=1 to run them.")
            return
        }
        func disk(_ arguments: String...) throws {
            let task = Process()
            task.executableURL = URL(fileURLWithPath: tool)
            task.arguments = arguments
            try task.run()
            task.waitUntilExit()
            guard task.terminationStatus == 0 else { throw Failure("hdiutil failed: \(arguments)") }
        }
        let library = try Catalogue(at: root.appending(path: "Publication"))
        try library.save([photo])
        for format in ["ExFAT", "MS-DOS FAT32"] {
            let scratch = files.temporaryDirectory.resolvingSymlinksInPath().appending(path: UUID().uuidString)
            let image = scratch.appending(path: "disk.dmg")
            let volume = scratch.appending(path: "volume", directoryHint: .isDirectory)
            try files.createDirectory(at: volume, withIntermediateDirectories: true)
            defer { rmdir(volume.path); rmdir(scratch.path) }
            try disk("create", "-quiet", "-size", "192m", "-fs", format, "-volname", "FSTEST", image.path)
            try disk("attach", "-quiet", "-nobrowse", "-noautoopen", "-mountpoint", volume.path, image.path)
            var failure: Error?
            do { try await publishFiles(photo, engine: engine, library: library, volume: volume, format: format) }
            catch { failure = error }
            try disk("detach", volume.path)
            try files.removeItem(at: image)
            if let failure { throw failure }
        }
    }

    @MainActor private static func publishFiles(_ photo: Photo, engine: Imaging, library: Catalogue,
                                                volume: URL, format: String) async throws {
        let files = FileManager.default
        let folder = volume.appending(path: "Café day", directoryHint: .isDirectory)
        try files.createDirectory(at: folder, withIntermediateDirectories: false)
        var options = ExportOptions()
        options.longEdge = 128
        for kind in [ExportFormat.jpeg, .tiff] {
            options.format = kind
            let item = try options.plan([photo])[0]
            let report = try await engine.deliver(item, folder: folder, options: options)
            guard let url = report.written.first, let image = CGImageSourceCreateWithURL(url as CFURL, nil) else {
                throw Failure("Missing \(kind) export on \(format). \(report.failed)")
            }
            try expect(CGImageSourceCreateImageAtIndex(image, 0, nil)?.width == 128,
                       "\(format) publishes a readable \(kind) export")
        }
        let copy = folder.appending(path: "Card.jpg")
        try Imaging.copyVerified(photo.url, to: copy, expected: photo.digest)
        try expect(try Data(contentsOf: copy) == Data(contentsOf: photo.url), "\(format) copies the complete original")
        let empty = folder.appending(path: "Empty.jpg")
        try Data().write(to: empty)
        do {
            try Imaging.copyVerified(photo.url, to: folder.appending(path: "EMPTY.JPG"), expected: photo.digest)
            throw Failure("An existing empty file was overwritten")
        } catch POSIXError.EEXIST {}
        try expect(try Data(contentsOf: empty).isEmpty, "\(format) respects an existing empty file with different case")

        let backup = folder.appending(path: "Shoot.flowstate")
        try await library.backup(to: backup)
        let cache = library.previews
        let restored = try Catalogue.project(backup, cache: cache)
        try expect(try restored.load().first?.digest == photo.digest, "\(format) opens the catalogue backup")
        var edited = photo
        edited.rating = 4
        try restored.save([edited])
        try expect(try Catalogue.project(backup, cache: cache).load().first?.rating == 4,
                   "\(format) saves and reopens a project")
        do {
            try await library.backup(to: backup)
            throw Failure("An existing project was overwritten")
        } catch let error as Failure where error.errorDescription == "This file already exists. Choose a new name." {}
        try expect(try Catalogue.project(backup, cache: cache).load().first?.rating == 4,
                   "\(format) preserves an existing project on a backup collision")
    }
}
