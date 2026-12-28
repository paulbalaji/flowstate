import Foundation
@testable import Flowstate
import Grain

// The host counts swap-outs system-wide. Only implicate this process if
// some of its own pages also entered the compressor during this check.
private func memoryUse() throws -> (peak: UInt64, compressed: UInt64, swapouts: UInt64) {
    var task = task_vm_info_data_t(), host = vm_statistics64_data_t()
    var count = mach_msg_type_number_t(MemoryLayout.size(ofValue: task) / 4)
    let mine = withUnsafeMutablePointer(to: &task) {
        $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
            task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
        }
    }
    count = mach_msg_type_number_t(MemoryLayout.size(ofValue: host) / 4)
    let system = withUnsafeMutablePointer(to: &host) {
        $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
            host_statistics64(mach_host_self(), HOST_VM_INFO64, $0, &count)
        }
    }
    guard mine == KERN_SUCCESS, system == KERN_SUCCESS else { throw Failure("Cannot measure memory use") }
    return (UInt64(task.ledger_phys_footprint_peak), task.compressed_lifetime, host.swapouts)
}

// Run first, before other checks can set the lifetime peak. Add and export
// each own a project, as in two windows sharing the same process budget.
@MainActor func checkPhotoMemory(_ temporary: URL) throws {
    let root = temporary.appending(path: "Concurrent")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: root) }
    let memory = ProcessInfo.processInfo.physicalMemory
    let limit = PhotoBudget.limit(memory)
    print("hw.memsize", memory, "photo budget", limit)
    let before = try memoryUse()
    let w = 7200, h = 4800
    let jpeg = try autoreleasepool { try plainPicture(w, h, white: 0.4) }
    let photos = try (0..<3).map { i in
        let url = root.appending(path: "Memory-\(i).jpg")
        let data = jpeg + Data([UInt8(i)])
        try data.write(to: url)
        return try workspacePhoto(url, bytes: data, width: w, height: h)
    }
    let folder = root.appending(path: "Delivery")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let db = try Catalogue.fixture(at: root.appending(path: "Out"))
    try db.save(photos)
    let delivery = try Library(catalogue: db)
    let adding = try Library(catalogue: Catalogue.fixture(at: root.appending(path: "In")))
    var result: Result<Void, Error>?
    Task {
        do {
            let batch = try await delivery.worker.prepareExport(photos, catalogue: photos, folder: folder, options: ExportOptions())
            delivery.export(batch)
            adding.ingest(photos.map(\.url), destination: nil, photographer: "")
            guard let add = adding.job, let export = delivery.job else { throw Failure("Missing simultaneous jobs") }
            let open = try await adding.viewer.preview(photos[0], edge: 2048)
            await add.value
            await export.value
            guard open.width > 0, adding.error == nil, delivery.error == nil, adding.photos.count == photos.count,
                  try FileManager.default.contentsOfDirectory(atPath: folder.path).count == photos.count else {
                throw Failure("Incomplete concurrent Add, preview or export")
            }
            result = .success(())
        } catch { result = .failure(error) }
    }
    try waitFor("Concurrent photo work did not finish") { result != nil }
    try result?.get()
    _ = adding.close()
    _ = delivery.close()
    let after = try memoryUse()
    print("Peak physical footprint", after.peak, "bytes, host swap-outs", after.swapouts - before.swapouts)
    guard after.peak <= limit else { throw Failure("Peak footprint exceeds the photo budget") }
    guard after.swapouts == before.swapouts || after.compressed == before.compressed else {
        throw Failure("Swap-outs during concurrent photo work with new compressed pages")
    }
    print("PASS Add, export and an open photo share the process memory budget")
}
