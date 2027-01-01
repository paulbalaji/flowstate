import Foundation
import GrainZig
@testable import Grain
import os

extension Checks {
    // Lifetime peak cannot be reset. Give each route a fresh process and
    // the admitted photo, so creating and importing the fixture don't count.
    static func exportMemoryChecks() async throws {
        for ext in ["ORF", "RW2", "unknown"] {
            let unmeasured = Photo(url: URL(filePath: "/example." + ext), digest: "", width: 6000, height: 4000,
                                   camera: "", lens: "", capture: "", settings: "", correctable: false)
            try expect(Delivery.Kind.jpeg.reservation(for: unmeasured) >= 64 * 6000 * 4000,
                       "unmeasured \(ext) keeps the full export allowance")
        }
        var brushed = Photo(url: URL(filePath: "/example.dng"), digest: "", width: 9520, height: 6336,
                            camera: "", lens: "", capture: "", settings: "", correctable: false)
        var noisy = brushed
        noisy.edits.finishing = FinishingEdits()
        noisy.edits.finishing?.luminance = 50
        let copies = Array(repeating: Delivery.Kind.jpeg.reservation(for: noisy), count: 3)
        try expect(PhotoBudget.exportWorkers(copies, memory: 16 << 30) == 3,
                   "three 60 MP copies with Noise still fit together at 16 GB")
        var smaller = Photo(url: URL(filePath: "/example.dng"), digest: "", width: 6000, height: 4000,
                            camera: "", lens: "", capture: "", settings: "", correctable: false)
        smaller.edits = noisy.edits
        try expect(PhotoBudget.exportWorkers(Array(repeating: Delivery.Kind.jpeg.reservation(for: smaller), count: 3), memory: 8 << 30) == 3,
                   "three 24 MP DNGs with Noise still fit together at 8 GB")
        // An R6 Mark III file peaked at 864 MB. Two still run at 8 GB and three at 16 GB.
        var canon = Photo(url: URL(filePath: "/example.cr3"), digest: "", width: 6960, height: 4640,
                          camera: "", lens: "", capture: "", settings: "", correctable: false)
        canon.edits = noisy.edits
        let reserved = Delivery.Kind.jpeg.reservation(for: canon)
        try expect(Double(reserved) >= 1.03 * 864e6, "a CR3 with Noise keeps 3% to spare, \(reserved) reserved")
        try expect([8, 16].map { PhotoBudget.exportWorkers([reserved, reserved, reserved], memory: $0 << 30) } == [2, 3],
                   "CR3 exports with Noise keep their worker counts")
        brushed.edits.masks = try paintedMask(brushed, follow: true)
        let charge = Delivery.Kind.jpeg.reservation(for: brushed)
        try expect(charge >= 64 * 9520 * 6336 && PhotoBudget.exportWorkers([charge, charge, charge], memory: 48 << 30) == 3,
                   "three brushed 60 MP RAWs still fit together at 48 GB")
        var jpeg = Photo(url: URL(filePath: "/example.jpg"), digest: "", width: 6000, height: 4000,
                         camera: "", lens: "", capture: "", settings: "", correctable: false)
        jpeg.edits.basic = BasicEdits()
        jpeg.edits.basic?.texture = 65
        let charges = Array(repeating: Delivery.Kind.jpeg.reservation(for: jpeg), count: 3)
        try expect(PhotoBudget.exportWorkers(charges, memory: 16 << 30) == 3,
                   "three 24 MP JPEGs with Texture still fit together at 16 GB")
        guard sg_metal_warm() else { print("SKIP Export memory without Metal"); return }
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let raw = folder.appending(path: "sample.dng"), picture = folder.appending(path: "finished.jpg")
        let large = folder.appending(path: "large.jpg"), zoomed = folder.appending(path: "zoomed.dng")
        try syntheticDNG(model: "Test", at: raw, width: 3072, height: 2048)
        // Digital zoom leaves the whole sensor in the file.
        try syntheticDNG(model: "Test", at: zoomed, width: 6000, height: 4000, crop: (768, 512))
        // Texture uses a whole guide at 8 × 1024 × 1024 pixels, then switches to bands.
        try fixture(at: picture, stripes: true, width: 4096, height: 2048)
        try fixture(at: large, stripes: true, width: 9520, height: 6336)
        let engine = Imaging(previews: folder)
        for url in [raw, zoomed, picture, large] {
            let photo = try await engine.ingest(url)
            let record = folder.appending(path: "photo.json")
            try JSONEncoder().encode(photo).write(to: record)
            var cases: [(ExportFormat, String)] = [(.jpeg, "exposure"), (.tiff, "exposure"), (.tiff, "brush")]
            if url == zoomed {
                cases = [(.jpeg, "exposure"), (.jpeg, "noise")]
            } else if photo.isRaw {
                cases += [(.raw, "exposure"), (.jpeg, "noise"), (.jpeg, "noise and sharpening")]
            } else if url == large { cases = [(.jpeg, "sharpening")] }
            else { cases.append((.jpeg, "texture")) }
            for (format, edit) in cases {
                let child = Process()
                child.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
                child.arguments = ["--export-memory", record.path, format.rawValue, edit]
                try child.run()
                child.waitUntilExit()
                try expect(child.terminationStatus == 0,
                           "\(photo.format) to \(format.rawValue) with \(edit) fits its reservation")
            }
        }
    }

    static func exportMemory() async throws {
        guard CommandLine.arguments.count == 5 else { throw Failure("Missing export memory arguments") }
        let record = URL(fileURLWithPath: CommandLine.arguments[2])
        guard let format = ExportFormat(rawValue: CommandLine.arguments[3]), sg_metal_warm() else { throw Failure("Export setup") }
        let folder = record.deletingLastPathComponent()
        var photo = try JSONDecoder().decode(Photo.self, from: Data(contentsOf: record))
        let edit = CommandLine.arguments[4]
        switch edit {
        case "exposure", "brush":
            photo.edits.exposure = 0.35
            if edit == "brush" { photo.edits.masks = try paintedMask(photo, follow: true) }
        case "texture":
            photo.edits.basic = BasicEdits()
            photo.edits.basic?.texture = 65
        case "noise", "noise and sharpening":
            photo.edits.exposure = 0.35
            photo.edits.finishing = FinishingEdits()
            photo.edits.finishing?.luminance = 50
            photo.edits.finishing?.sharpen = edit == "noise" ? 0 : 80
        case "sharpening":
            photo.edits.finishing = FinishingEdits()
            photo.edits.finishing?.sharpen = 40
        default: throw Failure("Unknown export edit")
        }
        var options = ExportOptions()
        options.prefix = photo.url.deletingPathExtension().lastPathComponent + "-" + edit
        options.format = format
        let engine = Imaging(previews: folder, memory: 16 << 30)
        let batch = try await engine.prepareExport([photo], project: [photo], folder: folder, options: options)
        let charge = OSAllocatedUnfairLock(initialState: UInt64(0))
        PhotoBudget.transferred = { _ in charge.withLock { $0 = max($0, PhotoBudget.counts.reserved) } }
        defer { PhotoBudget.transferred = nil }
        let idle = try footprint().ri_phys_footprint
        let reports = try await engine.export(batch)
        let peak = try footprint().ri_lifetime_max_phys_footprint
        let bytes = charge.withLock { $0 }
        try expect(reports.flatMap(\.written).count == 1 && PhotoBudget.counts.reserved == 0,
                   "Export wrote one file and returned its reservation")
        try expect((peak - idle) * 103 <= bytes * 100,
                   "Export used \(peak - idle) bytes above idle, reserved \(bytes)")
    }

    private static func footprint() throws -> rusage_info_v4 {
        var info = rusage_info_v4()
        let status = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(getpid(), RUSAGE_INFO_V4, $0) }
        }
        guard status == 0 else { throw Failure("Cannot measure memory use") }
        return info
    }
}
