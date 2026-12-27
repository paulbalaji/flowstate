import Foundation
import GrainZig

// The plan owns no file handles or source data after review begins.
package struct ClassicImport: Sendable {
    package let name: String
    package let photos: [Photo]
    package let report: sg_classic_report
    package let offline: [String: Int]

    private final class Builder {
        let known: Set<String>
        var paths: Set<PathKey>
        var photos = [Photo]()
        var offline = [String: Int]()
        let decoder = JSONDecoder()

        init(known: Set<String>, existing: [Photo]) {
            self.known = known
            paths = Set(existing.map(\.id))
        }

        func append(_ item: sg_classic_item) -> Int32 {
            let source = String(cString: item.id)
            let path = String(cString: item.path)
            let url = URL(fileURLWithPath: path, isDirectory: false)
            guard url.path.utf8.elementsEqual(path.utf8),
                  Imaging.extensions.contains(url.pathExtension.lowercased()) else { return -3 }
            guard !known.contains(source), paths.insert(PathKey(path)).inserted else { return -2 }
            let data = Data(bytes: item.albums, count: strlen(item.albums))
            guard let names = try? decoder.decode(Set<String>.self, from: data),
                  names.allSatisfy({ !$0.utf8.contains(0) }) else { return -1 }
            let stamp = try? FileStamp(url)
            let available = stamp?.placeholder == false
            if !available {
                let parts = url.pathComponents
                let volume = parts.count > 2 && parts[1] == "Volumes" ? parts[2] : "This Mac"
                offline[volume, default: 0] += 1
            }
            let capture = String(cString: item.capture)
            var photo = Photo(url: url, digest: UUID().uuidString, width: max(1, Int(item.width)),
                              height: max(1, Int(item.height)), camera: "", lens: "", capture: capture,
                              settings: "", correctable: false)
            photo.classicID = source
            photo.pending = Photo.Pending(stamp: available ? stamp : nil, credit: "", capture: capture)
            photo.flag = item.pick == 1 ? .pick : item.pick == -1 ? .reject : .none
            photo.rating = Int(item.rating)
            photo.albums = names
            photo.rendering = Rendering()
            photos.append(photo)
            return Int32(names.count * 2 + (available ? 0 : 1))
        }
    }

    static func read(_ url: URL, known: Set<String>, existing: [Photo]) throws -> Self {
        guard url.isFileURL, url.pathExtension.lowercased() == "lrcat" else { throw Failure("Choose a Lightroom Classic catalogue.") }
        let builder = Builder(known: known, existing: existing)
        var report = sg_classic_report()
        let reason = sg_classic_plan(url.path, FileManager.default.temporaryDirectory.path,
                                     Unmanaged.passUnretained(builder).toOpaque(), { context, row in
            Unmanaged<Builder>.fromOpaque(context!).takeUnretainedValue().append(row!.pointee)
        }, { _ in Task.isCancelled ? 1 : 0 }, &report)
        try Task.checkCancellation()
        if let reason { throw Failure(String(cString: reason)) }
        return Self(name: url.lastPathComponent, photos: builder.photos, report: report, offline: builder.offline)
    }
}
