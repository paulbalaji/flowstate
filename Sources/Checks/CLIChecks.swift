import Foundation
import Grain

extension Checks {
    static func cliWarm(_ arguments: [String], in root: URL) async throws {
        guard arguments.count == 1 else { throw Failure("Supply one RAW for the preview timing.") }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let source = URL(fileURLWithPath: arguments[0])
        let engine = Imaging(previews: root.appending(path: "Previews"), alone: { false })
        let session = ExportPreviewSession(imaging: engine)
        var options = ExportOptions()
        options.longEdge = 640
        for (index, exposure) in [0.0, 0.35].enumerated() {
            let start = DispatchTime.now()
            var photo = try await session.inspect(source)
            try expect(photo.isRaw, "Preview timing requires a RAW")
            photo.edits.exposure = exposure
            let frame = try await session.preview(photo, options: options)
            let output = root.appending(path: "look-\(index).jpg")
            try await engine.writeRenderedJPEG(frame.image, to: output, options: options)
            let milliseconds = Double(DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds) / 1e6
            let size = try output.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
            print("look \(index + 1): \(String(format: "%.2f", milliseconds)) ms, \(size) bytes")
        }
    }

    static func cliWarmParity(_ photo: Photo, engine: Imaging) async throws {
        let session = ExportPreviewSession(imaging: engine)
        let imported = try await session.inspect(photo.url)
        var options = ExportOptions()
        options.longEdge = 640
        _ = try await session.preview(imported, options: options)
        var trial = imported
        trial.edits.exposure += 0.35
        let warm = try await session.preview(trial, options: options).image
        let cold = try await engine.exportPreview(trial, options: options)
        let warmBytes = warm.dataProvider?.data as Data?
        try expect(warmBytes != nil && warmBytes == cold.dataProvider?.data as Data?, "Warm and cold previews disagree")
    }

    @MainActor static func cliParity(_ paths: [String], in root: URL) async throws {
        guard paths.count == 4 else { throw Failure("Supply the CLI, then neutral, edited and saturated RAWs.") }
        let tool = URL(fileURLWithPath: paths[0])
        let previews = root.appending(path: "Previews")
        try FileManager.default.createDirectory(at: previews, withIntermediateDirectories: true)
        let engine = Imaging(previews: previews, alone: { false })
        let original = paths.dropFirst().map { URL(fileURLWithPath: $0) }
        for (index, url) in original.enumerated() {
            var photo = try await engine.ingest(url)
            try expect(photo.isRaw, "CLI parity requires RAW inputs")
            if index == 0 { photo.edits = Edits() }
            if index == 1 {
                var edits = photo.edits.basic ?? BasicEdits()
                var film = Film(.n1)
                film.grain = 0
                edits.profile = .film(film)
                edits.shadows = 35
                photo.edits.basic = edits
            }
            let row = root.appending(path: "Case-\(index)")
            try FileManager.default.createDirectory(at: row, withIntermediateDirectories: true)
            let recipe = row.appending(path: "edits.json")
            struct Record: Encodable {
                let renderingVersion = Rendering.current
                let edits: Edits
            }
            try JSONEncoder().encode(Record(edits: photo.edits)).write(to: recipe)
            let preset = index == 1 ? try PresetStore(root: row).save(name: "Film and Shadows", folder: "Checks",
                                                                    edits: photo.edits, raw: true, groups: [.profile, .shadows]) : nil
            if index == 1 {
                let fromCLI = row.appending(path: "Trial.fspreset")
                try runCLI(tool, ["preset", photo.url.path, "--record", recipe.path, "--output", fromCLI.path])
                guard let saved = PresetStore(root: row).scan().presets.first(where: { $0.id == fromCLI }) else {
                    throw Failure("Read Presets Again could not read the CLI preset.")
                }
                var reapplied = try await engine.inspect(photo.url)
                saved.apply(to: &reapplied)
                try expect(reapplied.edits.profile == photo.edits.profile && reapplied.edits.basic?.shadows == 35,
                           "A CLI preset restores Film and Shadows when the app reads it")
                try await cliWarmParity(photo, engine: engine)
            }
            for format in [ExportFormat.tiff, .jpeg] {
                var options = ExportOptions()
                options.format = format
                let batch = try await engine.prepareExport([photo], project: [photo], folder: row, options: options)
                let results = try await engine.export(batch)
                guard let report = results.first, let reference = report.written.first else {
                    throw Failure("App export failed: \(results.first?.failed.first ?? "no output").")
                }
                let target = row.appending(path: format == .tiff ? "cli.tif" : "cli.jpg")
                let edits: [String]
                if format == .jpeg, let preset { edits = ["--preset", preset.id.path] }
                else { edits = ["--record", recipe.path] }
                try runCLI(tool, ["render", url.path, "--output", target.path] + edits)
                let expected = try Data(contentsOf: reference, options: .mappedIfSafe)
                let actual = try Data(contentsOf: target, options: .mappedIfSafe)
                try expect(expected == actual, "App and CLI exports differ for case \(index) \(format.rawValue)")
                print("CLI parity case \(index) \(format.rawValue): \(actual.count) identical bytes")
                try FileManager.default.removeItem(at: reference)
                try FileManager.default.removeItem(at: target)
            }
        }
    }

    private static func runCLI(_ tool: URL, _ arguments: [String]) throws {
        let cli = Process()
        cli.executableURL = tool
        cli.arguments = arguments
        let reply = Pipe()
        cli.standardOutput = reply
        try cli.run()
        let bytes = reply.fileHandleForReading.readDataToEndOfFile()
        cli.waitUntilExit()
        try expect(cli.terminationStatus == 0, "CLI \(arguments[0]) exited with status \(cli.terminationStatus)")
        _ = try JSONSerialization.jsonObject(with: bytes)
    }
}
