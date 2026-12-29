import Foundation
import Grain

extension Checks {
    static func stampChecks(_ photo: Photo, engine: Imaging, root: URL) async throws {
        let files = FileManager.default
        for step in [10_000_000, 2_000_000_000] {
            let folder = root.resolvingSymlinksInPath().appending(path: UUID().uuidString)
            try files.createDirectory(at: folder, withIntermediateDirectories: false)
            defer { try? files.removeItem(at: folder) }

            @Sendable func roundTime(_ fd: Int32) throws {
                var info = stat()
                guard fstat(fd, &info) == 0 else { throw Failure("Missing test file") }
                if info.st_mode & S_IFMT == S_IFDIR { return }
                let time = info.st_mtimespec.tv_sec * 1_000_000_000 + info.st_mtimespec.tv_nsec
                let rounded = time / step * step
                let modified = timespec(tv_sec: rounded / 1_000_000_000, tv_nsec: rounded % 1_000_000_000)
                guard futimens(fd, [info.st_atimespec, modified]) == 0 else { throw Failure("Cannot round test time") }
            }
            func roundFile(_ url: URL) throws {
                let handle = try FileHandle(forWritingTo: url)
                defer { try? handle.close() }
                try roundTime(handle.fileDescriptor)
            }

            var options = ExportOptions()
            options.prefix = "Print"
            options.longEdge = 128
            let target = folder.appending(path: "Print-0001.jpg")
            var plan = try options.plan([photo])[0]
            plan.didPublish = roundTime
            let fresh = try await engine.deliver(plan, folder: folder, options: options)
            try expect(fresh.written == [target], "export across rename at \(step) ns \(fresh.failed)")

            options.conflict = .replace
            let old = Data("old export".utf8)
            try old.write(to: target)
            let batch = try await engine.prepareExport([photo], catalogue: [], folder: folder, options: options) { _ in
                throw POSIXError(.ENOTSUP)
            }
            let cancelled = try await Task {
                withUnsafeCurrentTask { $0?.cancel() }
                return try await engine.export(batch)
            }.value
            guard let retryBatch = batch.retry(cancelled) else { throw Failure("Missing cancelled export") }
            try roundFile(target)
            let replaced = try await engine.export(retryBatch)[0]
            try expect(try replaced.written == [target] && replaced.retainedPrevious &&
                       Data(contentsOf: folder.appending(path: "Print-0001-2.jpg")) == old,
                       "replace after confirmation at \(step) ns \(replaced.failed)")

            try roundFile(target)
            let stale = try await engine.prepareExport([photo], catalogue: [], folder: folder, options: options) { _ in
                throw POSIXError(.ENOTSUP)
            }
            let writer = try FileHandle(forWritingTo: target)
            var fixed = stat()
            guard fstat(writer.fileDescriptor, &fixed) == 0 else { throw Failure("Missing replacement") }
            try writer.write(contentsOf: Data([0]))
            guard futimens(writer.fileDescriptor, [fixed.st_atimespec, fixed.st_mtimespec]) == 0 else {
                throw Failure("Cannot restore the modification time")
            }
            try writer.close()
            let refused = try await engine.export(stale)[0]
            try expect(try refused.failed == ["Print-0001.jpg · File changed since confirmation."] &&
                       Data(contentsOf: target).first == 0, "refuse same-size changes at \(step) ns")

            options.prefix = "Process"
            let rendered = try await engine.deliver(options.plan([photo])[0], folder: folder, options: options)
            guard let output = rendered.written.first else { throw Failure("Missing JPEG \(rendered.failed)") }
            try roundFile(output)
            try expect(try rendered.renderedFile?.verifiedURL() == output, "post-processing at \(step) ns")

            let copy = folder.appending(path: photo.name)
            try await Imaging.copyVerified(photo.url, to: copy, expected: photo.digest, flush: { fd in
                try Imaging.flush(fd)
                if files.fileExists(atPath: copy.path) { try roundFile(copy) }
            })
            try expect(try Data(contentsOf: copy) == Data(contentsOf: photo.url), "copy across directory flush at \(step) ns")

            try Data(contentsOf: photo.url).write(to: copy)
            let contents = try files.contentsOfDirectory(atPath: folder.path).sorted()
            let retry = try await ImportBatch(engine: engine, destination: folder, photographer: "", library: [])
            guard let item = try await retry.transfer(photo.url, flush: roundTime) else { throw Failure("Skipped retry") }
            try roundFile(copy)
            guard let recovered = try await retry.open(item, publish: { _ in true }) else { throw Failure("Retry did not publish the recovered copy") }
            try roundFile(copy)
            let failures = await retry.recheck()
            try expect(try recovered.url == copy && recovered.digest == photo.digest && failures.isEmpty &&
                       files.contentsOfDirectory(atPath: folder.path).sorted() == contents,
                       "retry takes over the complete uncatalogued copy at \(step) ns")

            let library = try Catalogue.fixture(at: folder.appending(path: "Library"))
            try library.save([recovered])
            let moved = folder.appending(path: "Moved.JPG")
            try files.moveItem(at: copy, to: moved)
            try Data(contentsOf: photo.url).write(to: moved)
            let moves = try await VerifiedMove.verify([(recovered, moved)])
            try roundFile(moved)
            _ = try await library.commitRelinks(moves)
            try expect(try library.load().first?.url == moved, "relink after verification at \(step) ns")
        }
    }
}
