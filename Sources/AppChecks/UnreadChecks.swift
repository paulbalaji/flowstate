import AppKit
@testable import Flowstate
@testable import Grain

enum UnreadCopies: String { case drive, project, quit }

/// Copy adds a RAW with its camera picture and reads its own pixels later. If the drive goes, another project opens or
/// flowstate quits before that, it goes on where it stopped. Healthy photos stay healthy. The damaged one is named once,
/// and its tile says so from then on.
@MainActor func checkUnreadCopies(_ root: URL, _ pause: UnreadCopies) throws -> Bool {
    guard hasSession else { return false }
    let manager = FileManager.default
    let names = ["one.arw", "two.arw", "three.arw"], damaged = names[1]
    let base = root.resolvingSymlinksInPath().appending(path: "Unread " + pause.rawValue, directoryHint: .isDirectory)
    let card = base.appending(path: "Card"), copies = base.appending(path: "Copies"), away = base.appending(path: "Away")
    var home = base.appending(path: "Project")
    for folder in [card, copies] { try manager.createDirectory(at: folder, withIntermediateDirectories: true) }
    for (i, name) in names.enumerated() {
        try greyARW(UInt16(6000 + i), damaged: name == damaged).write(to: card.appending(path: name))
    }
    func open() throws -> Library { try Library(project: Project.fixture(at: home)) }
    func finish(_ lib: Library) throws { try waitFor("The checks never end, \(lib.checkingRAW) left") { lib.checkingRAW == 0 } }
    /// A drive that goes or returns also sends macOS’s message, and CardMonitor then does this. A folder alone can move before its watch runs.
    func message(_ lib: Library) { lib.monitor?.watchFolders(); lib.monitor?.request() }
    func broken(_ lib: Library) -> [String] { lib.photos.filter { lib.viewer.engineFailure($0) != nil }.map(\.name) }

    var lib = try open()
    defer { lib.stopMonitoring() }
    // A held slider keeps every RAW waiting.
    PhotoBudget.drag(lib.viewer, held: true)
    let copying = lib.viewer
    defer { PhotoBudget.drag(copying, held: false) }
    lib.ingest(names.map { card.appending(path: $0) }, destination: copies, photographer: "")
    try waitFor("Copy did not finish") { lib.job == nil }
    guard lib.error == nil, lib.photos.count == names.count, lib.checkingRAW == names.count, lib.unreadableCopies.isEmpty else {
        throw Failure("Copy itself: \(lib.photos.count) photos, \(lib.checkingRAW) left, \(lib.error ?? lib.status)")
    }
    switch pause {
    case .drive:
        try manager.moveItem(at: copies, to: away)
        message(lib)
        PhotoBudget.drag(copying, held: false)
        try waitFor("The missing drive isn’t Offline") { lib.photos.allSatisfy { lib.issue(for: $0) == .offline } }
        try finish(lib)
        guard lib.error == nil, lib.unreadableCopies.isEmpty, broken(lib).isEmpty else {
            throw Failure("A missing drive counts as \(lib.unreadableCopies.count) damaged RAWs")
        }
        try manager.moveItem(at: away, to: copies)
        message(lib)
    case .project, .quit:
        _ = try lib.project.afterSaves()
        if pause == .quit {
            // What is on disk in this moment is all that the next start has.
            let next = base.appending(path: "Next start")
            try manager.copyItem(at: home, to: next)
            home = next
        }
        guard lib.close() else { throw Failure("Cannot leave the project") }
        PhotoBudget.drag(copying, held: false)
        lib = try open()
        lib.startMonitoring()
    }
    try waitFor("Nobody hears about the damaged RAW") { !lib.unreadableCopies.isEmpty }
    try finish(lib)
    guard lib.unreadableCopies.count == 1, lib.unreadableCopies[0].reason.contains("/\(damaged) · Copied but couldn’t be read."),
          lib.error == nil, broken(lib) == [damaged] else {
        throw Failure("Named \(lib.unreadableCopies.map(\.reason)), marked \(broken(lib))")
    }

    // From now on its tile says so before anybody opens it, and nobody is told again.
    _ = try lib.project.afterSaves()
    guard lib.close() else { throw Failure("Cannot leave the project") }
    lib = try open()
    guard broken(lib) == [damaged] else { throw Failure("After reopening, the marked photos are \(broken(lib))") }
    lib.startMonitoring()
    try finish(lib)
    guard lib.unreadableCopies.isEmpty, lib.error == nil, broken(lib) == [damaged] else {
        throw Failure("After reopening: \(lib.unreadableCopies.count) named again, marked \(broken(lib))")
    }

    // Locate can find it with new metadata. The pixels are still damaged.
    guard var found = lib.photos.first(where: { $0.name == damaged }) else { throw Failure("No damaged RAW") }
    let old = found.url
    found.digest = String(found.digest.reversed())
    lib.applyRelinks([old: [found]])
    guard broken(lib) == [damaged] else { throw Failure("After Locate, the marked photos are \(broken(lib))") }
    return true
}

/// An even grey ARW with a camera picture of its own. A damaged one claims wavelets where it has plain pixels, so only
/// reading them shows it.
private func greyARW(_ level: UInt16, damaged: Bool) -> Data {
    typealias Field = (tag: UInt16, type: UInt16, count: Int, value: Data)
    func bytes(_ value: some FixedWidthInteger) -> Data { withUnsafeBytes(of: value.littleEndian) { Data($0) } }
    func long(_ tag: UInt16, _ value: Int) -> Field { (tag, 4, 1, bytes(UInt32(value))) }
    func short(_ tag: UInt16, _ values: UInt16...) -> Field { (tag, 3, values.count, Data(values.flatMap(bytes))) }
    func directory(_ fields: [Field]) -> Data {
        var data = bytes(UInt16(fields.count))
        for field in fields {
            data += bytes(field.tag) + bytes(field.type) + bytes(UInt32(field.count)) + field.value + Data(count: 4 - field.value.count)
        }
        return data + Data(count: 4)
    }
    let width = 768, height = 512, size = { 2 + $0 * 12 + 4 }
    let sensor = 8 + size(12), depths = sensor + size(14), picture = depths + 6, pixels = picture + width * height * 3
    var file = Data([0x49, 0x49, 42, 0, 8, 0, 0, 0])
    file += directory([long(254, 1), long(256, width), long(257, height), (258, 3, 3, bytes(UInt32(depths))), short(259, 1), short(262, 2),
                       long(273, picture), short(274, 1), short(277, 3), long(278, height), long(279, width * height * 3), long(330, sensor)])
    file += directory([long(254, 0), short(256, UInt16(width)), short(257, UInt16(height)), short(258, 14), short(259, damaged ? 32766 : 1),
                       short(262, 32803), long(273, pixels), short(277, 1), long(278, height), long(279, width * height * 2), short(284, 1),
                       short(28672, damaged ? 6 : 0), short(33421, 2, 2), (33422, 1, 4, Data([0, 1, 1, 2]))])
    file += Data([8, 0, 8, 0, 8, 0]) + Data(repeating: 128, count: width * height * 3)
    for _ in 0..<width * height { file += bytes(level) }
    return file
}
