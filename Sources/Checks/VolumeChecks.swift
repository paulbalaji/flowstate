import ImageIO
import Foundation
import Grain
import os

extension Checks {
    @MainActor static func volumeChecks(_ photo: Photo, engine: Imaging) async throws {
        let manager = FileManager.default
        let tool = "/usr/bin/hdiutil"
        guard manager.isExecutableFile(atPath: tool) else {
            print("SKIPPED export disk images because hdiutil is missing.")
            return
        }
        // A stalled disk image blocks every app that lists drives until the Mac restarts.
        let environment = ProcessInfo.processInfo.environment
        guard environment["CI"] != nil || environment["FLOWSTATE_TEST_DISKS"] != nil else {
            print("SKIPPED export disk images outside CI. Set FLOWSTATE_TEST_DISKS=1 to run them.")
            return
        }
        // The pending export keeps an O_EVTONLY directory for the remount check.
        // It appears in lsof but cannot block eject. A regular directory or file can.
        func holdsVolume(_ device: dev_t) -> Bool {
            var file = stat()
            for fd in 0..<getdtablesize() where fstat(fd, &file) == 0 && file.st_dev == device {
                let flags = fcntl(fd, F_GETFL)
                if file.st_mode & S_IFMT != S_IFDIR || flags == -1 || flags & O_EVTONLY == 0 { return true }
            }
            return false
        }
        func disk(_ arguments: String...) throws {
            let deadline = ContinuousClock.now + .seconds(4)
            var retryCreate = arguments.first == "create"
            while true {
                let task = Process(), errors = Pipe()
                task.executableURL = URL(fileURLWithPath: tool)
                task.arguments = arguments
                task.standardError = errors
                try task.run()
                let message = String(decoding: errors.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
                task.waitUntilExit()
                if task.terminationStatus == 0 { return }
                let failure = Failure("hdiutil failed: \(arguments) · \(message)")
                if retryCreate {
                    print("\(failure.localizedDescription) Retrying image creation once.")
                    retryCreate = false
                    continue
                }
                guard arguments.first == "detach", let volume = arguments.last, message.contains("Resource busy") else { throw failure }

                // Eject can fail after unmount. Never inspect or try to detach the host disk.
                var drive = stat(), parent = stat()
                guard stat(volume, &drive) == 0, stat(volume + "/..", &parent) == 0, drive.st_dev != parent.st_dev else {
                    print("The test volume is no longer mounted at \(volume).")
                    throw failure
                }
                let held = holdsVolume(drive.st_dev)
                func holders(_ options: [String]) throws {
                    let list = Process()
                    list.executableURL = URL(fileURLWithPath: "/usr/sbin/lsof")
                    list.arguments = ["-nP", "+fg"] + options + ["+f", "--", volume]
                    try list.run()
                    list.waitUntilExit()
                    guard list.terminationStatus == 0 || list.terminationStatus == 1 else { throw failure }
                }
                print("Busy volume \(volume), open files in Checks (\(getpid())):")
                try holders(["-a", "-p", String(getpid())])
                if held { throw failure }
                print("Other open files:")
                try holders(["-a", "-p", "^" + String(getpid())])
                guard ContinuousClock.now < deadline else { throw failure }
                Thread.sleep(forTimeInterval: 0.25)
            }
        }
        var deliveryTime = Duration.zero
        for format in ["ExFAT", "MS-DOS FAT32", "Case-sensitive APFS", "HFS+"] {
            let root = manager.temporaryDirectory.resolvingSymlinksInPath().appending(path: UUID().uuidString)
            let image = root.appending(path: "disk.dmg")
            let volume = root.appending(path: "volume", directoryHint: .isDirectory)
            try manager.createDirectory(at: volume, withIntermediateDirectories: true)
            defer { rmdir(volume.path); rmdir(root.path) }
            try disk("create", "-size", "192m", "-fs", format, "-volname", "FSTEST", image.path)
            try disk("attach", "-nobrowse", "-noautoopen", "-mountpoint", volume.path, image.path)
            var failure: Error?
            var pending: DeliveryBatch?
            var subfolder: DeliveryBatch?
            let destination = volume.appending(path: "Temporary folder", directoryHint: .isDirectory)
            var options = ExportOptions()
            options.prefix = "Pending"
            func identifier() throws -> String? {
                try URL(fileURLWithPath: volume.path).resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString
            }
            let original = try identifier()
            do {
                pending = try await engine.prepareExport([photo], project: [], folder: volume, options: options)
                if format == "ExFAT" || format.hasPrefix("MS-DOS") {
                    try manager.createDirectory(at: destination, withIntermediateDirectories: false)
                    subfolder = try await engine.prepareExport([photo], project: [], folder: destination, options: options)
                }
                deliveryTime += try await ContinuousClock().measure {
                    try await deliveryOnVolume(photo, engine: engine, volume: volume, format: format)
                }
                if format == "Case-sensitive APFS" {
                    try await retryOriginalChecks(photo, engine: engine, folder: volume, sensitive: true)
                }
                let library = try Project.fixture(at: root.appending(path: "Publication"))
                try library.save([photo])
                try await publishFiles(photo, library: library, volume: volume, format: format)
            }
            catch { failure = error }
            if let failure {
                // A failed check can still hold a file open. Never let ejecting hide the reason.
                try? disk("detach", volume.path)
                throw failure
            }
            try disk("detach", volume.path)
            guard let pending else { throw Failure("Missing eject fixture") }
            let stopped = try await engine.export(pending)[0]
            let file = volume.appending(path: "Pending-0001.jpg")
            defer { try? manager.removeItem(at: file) }
            try expect(stopped.written.isEmpty && !manager.fileExists(atPath: file.path) &&
                       stopped.failed == ["Pending-0001.jpg · “FSTEST” is disconnected. Reconnect it and try again. Originals are safe. No partial file was exported."],
                       "\(format) never delivers into a bare mount folder after ejection \(stopped.failed)")
            try disk("attach", "-nobrowse", "-noautoopen", "-mountpoint", volume.path, image.path)
            // macOS 15 gives a FAT32 drive a new identifier on every mount.
            let returned = try identifier(), identified = original != nil && returned == original
            if let subfolder {
                try manager.removeItem(at: destination)
                let lost = try await engine.export(subfolder)[0]
                try expect(lost.written.isEmpty && lost.failed.count == 1 && lost.failed[0].contains("Start the export again."),
                           "\(format) needs a new export when the destination disappeared during a remount")
            }
            let again = pending.retry([stopped])
            let resumed: DeliveryReport?
            if let again { resumed = try await engine.export(again)[0] } else { resumed = nil }
            let arrived = manager.fileExists(atPath: file.path)
            var restarted: DeliveryReport?
            if !identified {
                let batch = try await engine.prepareExport([photo], project: [], folder: volume, options: options)
                restarted = try await engine.export(batch)[0]
            }
            try disk("detach", volume.path)
            try manager.removeItem(at: image)
            try expect(identified || format.hasPrefix("MS-DOS"), "\(format) keeps its identifier when it reconnects")
            if identified {
                try expect(resumed?.failed == [] && arrived,
                           "\(format) carries on after the same drive reconnects \(resumed?.failed ?? [])")
            } else {
                try expect(resumed?.failed == ["Pending-0001.jpg · “FSTEST” was disconnected. Start the export again. Originals are safe. No partial file was exported."] &&
                           !arrived && restarted?.failed == [] && restarted?.written.count == 1,
                           "\(format) changed its identifier, so a drive that returns needs a new export \(resumed?.failed ?? [])")
            }
        }
        print("Export and replacement checks across all four file systems took \(deliveryTime)")
    }

    private static func deliveryOnVolume(_ photo: Photo, engine: Imaging, volume: URL, format: String) async throws {
        let folder = volume.appending(path: "Exports", directoryHint: .isDirectory)
        let files = FileManager.default
        try files.createDirectory(at: folder, withIntermediateDirectories: false)
        var options = ExportOptions()
        options.prefix = "Café day"
        options.longEdge = 128
        let first = folder.appending(path: "Café day-0001.jpg")
        let next = folder.appending(path: "Café day-0001-2.jpg")
        // macOS chooses which Trash to use, so follow the file it reports.
        let bin = OSAllocatedUnfairLock<URL?>(initialState: nil)
        func deliver(_ conflict: ExportConflict) async throws -> DeliveryReport {
            options.conflict = conflict
            bin.withLock { $0 = nil }
            let batch = try await engine.prepareExport([photo], project: [], folder: folder, options: options) { file in
                var moved: NSURL?
                try FileManager.default.trashItem(at: file, resultingItemURL: &moved)
                let url = moved as URL?
                bin.withLock { $0 = url }
            }
            let report = try await engine.export(batch)[0]
            guard report.failed.isEmpty else { throw Failure("\(format) \(conflict) \(report.failed)") }
            return report
        }
        var bytes = Data()
        for attempt in 1...40 {
            let fresh = try await deliver(.skip)
            guard try fresh.renderedFile?.verifiedURL() == first else {
                throw Failure("\(format) export \(attempt) failed \(fresh.skipped)")
            }
            bytes = try Data(contentsOf: first)
            guard bytes.count > 500, let image = CGImageSourceCreateWithData(bytes as CFData, nil),
                  CGImageSourceGetStatus(image) == .statusComplete else {
                throw Failure("\(format) incomplete export \(attempt)")
            }
            if attempt < 40 { try files.removeItem(at: first) }
        }
        print("PASS", format, "delivers 40 complete JPEGs")
        let previous = Data("previous export".utf8)
        try previous.write(to: first)
        let skipped = try await deliver(.skip)
        let numbered = try await deliver(.number)
        try expect(try skipped.skipped == [first.lastPathComponent + " · " + ExportConflict.skipped] &&
                   numbered.written == [next] && Data(contentsOf: next) == bytes &&
                   Data(contentsOf: first) == previous, "\(format) skips and numbers without overwriting")

        // FAT can report identical times for two different writes.
        options.conflict = .replace
        let fixed = [FileAttributeKey.modificationDate: Date(timeIntervalSince1970: 1_700_000_001)]
        try files.setAttributes(fixed, ofItemAtPath: first.path)
        let stale = try await engine.prepareExport([photo], project: [], folder: folder, options: options)
        let changed = Data(repeating: 42, count: previous.count)
        let writer = try FileHandle(forWritingTo: first)
        try writer.write(contentsOf: changed)
        try writer.close()
        try files.setAttributes(fixed, ofItemAtPath: first.path)
        let refused = try await engine.export(stale)[0]
        try expect(try refused.failed == [first.lastPathComponent + " · File changed since confirmation."] &&
                   Data(contentsOf: first) == changed, "\(format) refuses a same-size change after confirmation \(refused.failed)")
        func previousFiles() throws -> [URL] {
            try files.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil, options: .skipsHiddenFiles).filter {
                $0.lastPathComponent != first.lastPathComponent && $0.lastPathComponent != next.lastPathComponent
            }
        }
        for attempt in 1...10 {
            let prior = Data("previous export \(attempt)".utf8)
            try prior.write(to: first)
            let replacement = try await deliver(.replace)
            guard replacement.written == [first], try Data(contentsOf: first) == bytes, try Data(contentsOf: next) == bytes else {
                throw Failure("\(format) replacement \(attempt) failed \(replacement.skipped)")
            }
            if let saved = bin.withLock({ $0 }) {
                guard !replacement.retainedPrevious, try Data(contentsOf: saved) == prior else {
                    throw Failure("\(format) wrong previous export in the Trash")
                }
            } else {
                // A fresh volume may have no Trash.
                let saved = try previousFiles()
                guard replacement.retainedPrevious, saved.count == 1, let kept = saved.first,
                      replacement.replaced[first]?.contains(kept.lastPathComponent) == true,
                      try Data(contentsOf: kept) == prior else { throw Failure("\(format) previous export missing") }
                try files.removeItem(at: kept)
            }
        }
        print("PASS", format, "preserves all 10 replaced files")
        try previous.write(to: first)
        let batch = try await engine.prepareExport([photo], project: [], folder: folder, options: options) { _ in
            throw POSIXError(.ENOTSUP)
        }
        let kept = try await engine.export(batch)[0]
        let siblings = try previousFiles()
        try expect(try kept.written == [first] && Data(contentsOf: first) == bytes && siblings.count == 1 &&
                   kept.replaced[first]?.contains(siblings[0].lastPathComponent) == true && Data(contentsOf: siblings[0]) == previous,
                   "\(format) keeps the old file under a free number without Trash \(kept.failed)")

        // Empty files on FAT use the directory entry as the file number.
        try Data().write(to: first)
        let empty = try await deliver(.replace)
        try expect(try empty.written == [first] && Data(contentsOf: first) == bytes,
                   "\(format) replaces an empty file even if its number changes")

        let backup = siblings[0]
        let missing = folder.appending(path: "missing.jpg")
        try files.removeItem(at: first)
        let directory = open(folder.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard directory >= 0 else { throw Failure("Could not open the export folder") }
        defer { close(directory) }
        do {
            try Imaging.publishOrRestore(missing, to: first, backup: backup, in: directory) {}
            throw Failure("Published a missing export")
        } catch POSIXError.ENOENT {}
        try expect(try Data(contentsOf: first) == previous && !files.fileExists(atPath: backup.path),
                   "\(format) restores the old export on publication failure")

        try previous.write(to: backup)
        try changed.write(to: first)
        do {
            try Imaging.publishOrRestore(next, to: first, backup: backup, in: directory) {}
            throw Failure("Replaced a competing file")
        } catch let error as Failure where error.errorDescription ==
            "Could not restore the previous file. Check \(backup.lastPathComponent) and \(next.lastPathComponent)." {}
        try expect(try Data(contentsOf: first) == changed && Data(contentsOf: backup) == previous &&
                   Data(contentsOf: next) == bytes, "\(format) preserves all three files when another writer wins")
    }

    @MainActor private static func publishFiles(_ photo: Photo, library: Project, volume: URL, format: String) async throws {
        let files = FileManager.default
        let folder = volume.appending(path: "Café day", directoryHint: .isDirectory)
        try files.createDirectory(at: folder, withIntermediateDirectories: false)
        let copy = folder.appending(path: "Card.jpg")
        try await Imaging.copyVerified(photo.url, to: copy, expected: photo.digest)
        try expect(try Data(contentsOf: copy) == Data(contentsOf: photo.url), "\(format) copies the complete original")
        let empty = folder.appending(path: "Empty.jpg")
        try Data().write(to: empty)
        do {
            try await Imaging.copyVerified(photo.url, to: format == "Case-sensitive APFS" ? empty : folder.appending(path: "EMPTY.JPG"), expected: photo.digest)
            throw Failure("An existing empty file was overwritten")
        } catch POSIXError.EEXIST {}
        try expect(try Data(contentsOf: empty).isEmpty, "\(format) respects an existing empty file")

        let backup = folder.appending(path: "Shoot.flowstate")
        try await library.backup(to: backup)
        let cache = library.previews
        let restored = try Project.open(backup, cache: cache)
        try expect(try restored.load().first?.digest == photo.digest, "\(format) opens the catalogue backup")
        var edited = photo
        edited.rating = 4
        try restored.save([edited])
        try expect(try Project.open(backup, cache: cache).load().first?.rating == 4,
                   "\(format) saves and reopens a project")
        do {
            try await library.backup(to: backup)
            throw Failure("An existing project was overwritten")
        } catch let error as Failure where error.errorDescription == "This file already exists. Choose a new name." {}
        try expect(try Project.open(backup, cache: cache).load().first?.rating == 4,
                   "\(format) preserves an existing project on a backup collision")
    }
}
