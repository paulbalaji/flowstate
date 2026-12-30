import Foundation
@testable import Flowstate
import Grain

/// Stop before scanning if a disposable project could open the Mac's real presets.
@MainActor func checkPresetLocations(_ root: URL) throws {
    guard ProcessInfo.processInfo.environment["FLOWSTATE_HOME"] != nil, Preset.defaultLocations.isEmpty else {
        throw Failure("A test home still searches the Mac’s Adobe folders")
    }
    let files = FileManager.default
    let inside = Projects.home.appending(path: "Test presets")
    let outside = root.appending(path: "Other presets")
    defer { try? files.removeItem(at: inside) }
    let example = Data(#"<r:RDF xmlns:r="http://www.w3.org/1999/02/22-rdf-syntax-ns#"><r:Description xmlns:c="http://ns.adobe.com/camera-raw-settings/1.0/" c:Exposure2012="0.2"/></r:RDF>"#.utf8)
    for folder in [inside, outside] {
        try files.createDirectory(at: folder, withIntermediateDirectories: true)
        try example.write(to: folder.appending(path: "Light.xmp"))
    }
    try files.createSymbolicLink(at: inside.appending(path: "Link.xmp"), withDestinationURL: outside.appending(path: "Light.xmp"))
    let key = "presetLocations", defaults = UserDefaults.standard
    let previous = defaults.object(forKey: key)
    defer { defaults.set(previous, forKey: key) }
    defaults.set([inside.path, outside.path], forKey: key)
    let lib = try localLibrary(root.appending(path: "Preset locations"))
    lib.loadPresets()
    try waitFor("Preset search did not finish") { !lib.scanning }
    guard lib.presets.map(\.id) == [inside.appending(path: "Light.xmp")], lib.presetFailures.isEmpty else {
        throw Failure("Preset search left the test home or missed its own file")
    }
}
