import Grain
import GrainZig
import SwiftUI

@MainActor private func repair(_ library: Library, at x: Double, mode: String) throws {
    let dust = Array(#"{"version":1,"orientation":1,"spots":[{"id":"dust","mode":"\#(mode)","target":[\#(x),0.5],"source":[0.2,0.25],"size":0.05}]}"#.utf8)
    var spots: OpaquePointer?
    guard sg_spots_read(dust, dust.count, nil, 0, &spots) == 0, let spots, let photo = library.active else {
        throw Failure("Missing repair")
    }
    defer { sg_spots_release(spots) }
    var edits = photo.edits
    edits.repairs = try RepairRecord(copying: spots)
    library.commit(photo, edits)
}

@MainActor func checkLocalCopies(_ root: URL) throws {
    let catalogue = try Catalogue(at: root.appending(path: "Local settings"))
    let photos = try (0...1).map {
        try workspacePhoto(root.appending(path: "local-\($0).jpg"), bytes: Data([UInt8($0)]), width: 480, height: 320)
    }
    try catalogue.save(photos)
    let lib = try Library(catalogue: catalogue)
    lib.select(photos[1])
    lib.send(.develop)
    try repair(lib, at: 0.7, mode: "heal")
    let own = lib.photos[1].edits.repairs
    lib.select(photos[0])
    try repair(lib, at: 0.4, mode: "clone")
    lib.change { $0.edits.exposure = 1 }
    lib.selected = Set(photos.map(\.id))
    lib.syncImmediately()
    guard lib.photos[0].copyGroups == [.exposure], lib.photos[1].edits.exposure == 1,
          lib.photos[1].edits.repairs == own else { throw Failure("Quick Sync replaced a repair") }
    lib.autoSync = true
    lib.send(.heal)
    lib.heal.selected = 0
    lib.heal.update(lib) { $0.opacity = 0.45 }
    lib.heal.finish(lib)
    lib.autoSync = false
    guard lib.photos[1].edits.repairs == own else { throw Failure("Auto Sync changed a repair") }
    lib.beginSettings(.syncSettings)
    lib.confirmSettings([.heal])
    lib.beginSettings(.copySettings)
    lib.confirmSettings([.heal])
    lib.select(photos[1])
    lib.paste()
    guard try catalogue.load()[1].edits.repairs?.count == 2 else { throw Failure("Lost or duplicated repairs") }
}
