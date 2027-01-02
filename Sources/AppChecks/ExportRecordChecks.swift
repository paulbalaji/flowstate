import AppKit
@testable import Flowstate
import Grain

private struct StoredExportRecipe: Encodable {
    let renderingVersion: Int
    let edits: Edits
}

/// Export through the workspace and save the same project records for the command-line comparison.
@MainActor func exportStoredRecords(to root: URL, sources: [URL]) throws {
    let out = root.appending(path: "Export", directoryHint: .isDirectory)
    let manager = FileManager.default
    try manager.createDirectory(at: out, withIntermediateDirectories: true)
    let project = try Project.fixture(at: root.appending(path: "Project"))
    let engine = Imaging(previews: project.previews)
    var edits = Edits()
    edits.exposure = 0.35
    edits.contrast = 1.18
    edits.saturation = 1.15
    var basic = BasicEdits()
    basic.profile = .film(Film(.n1))
    (basic.highlights, basic.shadows, basic.whites, basic.blacks) = (-35, 30, 10, -15)
    edits.basic = basic
    var detail = FinishingEdits()
    detail.sharpen = 25
    edits.finishing = detail
    let masks = MaskRecord(json: #"{"version":1,"orientation":1,"masks":[{"id":"sky","name":"Sky","edits":{"exposure":-0.45},"components":[{"id":"top","shape":{"linear":{"start":[0,0],"end":[0,1]}}}]}]}"#)
    guard try MaskSet(masks).items(width: 600, height: 400).count == 1 else { throw Failure("The record needs one mask") }
    edits.masks = masks
    var imported: Result<[Photo], Error>?
    Task {
        do {
            var photos = [Photo]()
            for source in sources {
                var photo = try await engine.ingest(source)
                photo.edits = edits
                photos.append(photo)
            }
            imported = .success(photos)
        } catch { imported = .failure(error) }
    }
    try waitFor("The export originals did not open") { imported != nil }
    guard let photos = try imported?.get() else { throw Failure("No export originals") }
    try project.save(photos)

    let stage = try Stage(Library(project: project))
    let lib = stage.lib, previous = lib.previousExport
    defer { stage.close(); lib.previousExport = previous }
    var plan: Result<DeliveryBatch.Previous, Error>?
    Task {
        do {
            var options = ExportOptions()
            options.format = .tiff
            plan = .success(try await lib.worker.prepareExport(lib.photos, project: lib.photos, folder: out, options: options).previous)
        } catch { plan = .failure(error) }
    }
    try waitFor("No previous export") { plan != nil }
    lib.previousExport = try plan?.get()
    try stage.key(0, "a", .command)
    try stage.click("Export")
    try stage.click("Export 2 photos")
    let names = Set(sources.map { $0.deletingPathExtension().lastPathComponent + ".tif" })
    func exportedBoth() throws -> Bool { try Set(manager.contentsOfDirectory(atPath: out.path)) == names }
    try waitFor("The workspace did not finish exporting: \(stage.state)") {
        try lib.job == nil && (exportedBoth() || lib.exportSummary != nil)
    }
    guard try exportedBoth() else {
        let reasons = lib.exportSummary?.groups.map(\.reason).joined(separator: ", ") ?? ""
        throw Failure("The workspace did not export both TIFFs: \(stage.state) \(reasons)")
    }
    for photo in lib.photos {
        let record = StoredExportRecipe(renderingVersion: photo.renderingVersion, edits: photo.edits)
        let stem = photo.url.deletingPathExtension().lastPathComponent
        try JSONEncoder().encode(record).write(to: root.appending(path: stem + ".json"))
    }
}
