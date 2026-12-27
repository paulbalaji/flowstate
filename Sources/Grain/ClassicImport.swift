import Foundation
import GrainZig

// The plan owns no file handles or source data after review begins.
package struct ClassicImport: Sendable {
    package let name: String
    package let photos: [Photo]
    package let updates: [Photo]
    package var count: Int { photos.count + updates.count }
    package let partial, left: Int
    package let report: sg_classic_report
    package let offline: [String: Int]

    private final class Builder {
        let known: [String: Bool]
        var paths: Set<PathKey>
        var files = Set<FileStamp.Identity>()
        var photos = [Photo](), updates = [Photo]()
        var eligible = [String: Photo]()
        var partial = 0, left = 0
        var offline = [String: Int]()
        let decoder = JSONDecoder()

        init(known: [String: Bool], existing: [Photo]) {
            self.known = known
            paths = Set(existing.map(\.id))
            for photo in existing {
                if Task.isCancelled { break }
                if photo.virtualCopy == nil, let stamp = try? FileStamp(photo.url) { files.insert(stamp.identity) }
                if let id = photo.classicID, known[id] == false, photo.edits == Edits() {
                    eligible[id] = photo
                }
            }
        }

        // Consume the current state while the SQLite row is borrowed.
        // Neither the literal table nor its syntax tree survives review.
        func transfer(_ item: sg_classic_item, to photo: inout Photo) throws {
            guard let settings = item.settings else { return }
            let preset: Preset
            do {
                preset = try Preset(url: photo.url, data: Data(bytes: settings, count: item.length), source: SG_CATALOGUE,
                                    width: Int(item.width), height: Int(item.height), orientation: Int(item.orientation))
            } catch Preset.TranslationFailure.unknownProcess {
                photo.classicNote = .init(changes: [], adapted: [], skipped: ["All edits (unverified process version)"])
                return
            } catch Preset.TranslationFailure.invalid {
                photo.classicNote = .init(changes: [], adapted: [], skipped: ["All edits (unreadable settings)"])
                return
            }
            let skipped = Preset.labels(preset.unsupported)
            guard !preset.supported.isEmpty else {
                photo.classicNote = .init(changes: [], adapted: [], skipped: skipped)
                return
            }
            preset.apply(to: &photo)
            let groups = photo.edits.modifiedGroups
            let changes = EditGroup.allCases.filter { groups.contains($0) && $0 != .profile }.map(\.title)
            var adapted = [preset.adaptedProfile].compactMap { $0 }
            if preset.extendedCurve { adapted.append("Tone curve extended to black or white") }
            photo.classicNote = .init(changes: changes.isEmpty && adapted.isEmpty ? Preset.labels(preset.supported) : changes,
                                      adapted: adapted, skipped: skipped)
            if !skipped.isEmpty { partial += 1 }
        }

        func append(_ item: sg_classic_item) -> Int32 {
            let source = String(cString: item.id)
            if known[source] != nil {
                guard item.settings != nil, var photo = eligible[source] else { return -2 }
                do { try transfer(item, to: &photo) } catch { return -1 }
                guard photo.classicNote?.applied == true else { return -2 }
                updates.append(photo)
                return -4
            }
            let path = String(cString: item.path)
            let url = URL(fileURLWithPath: path, isDirectory: false)
            guard url.path == path,
                  Imaging.extensions.contains(url.pathExtension.lowercased()) else { return -3 }
            guard !paths.contains(PathKey(url.path)) else { return -2 }
            let data = Data(bytes: item.albums, count: strlen(item.albums))
            guard let names = try? decoder.decode(Set<String>.self, from: data),
                  names.allSatisfy({ !$0.utf8.contains(0) }) else { return -1 }
            let stamp = try? FileStamp(url)
            let available = stamp?.placeholder == false
            if let stamp, files.contains(stamp.identity) { return -6 }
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
            if let stamp, available, !photo.pendingMatch(url, stamp) { return -5 }
            paths.insert(photo.id)
            if let stamp { files.insert(stamp.identity) }
            photo.flag = item.pick == 1 ? .pick : item.pick == -1 ? .reject : .none
            photo.rating = Int(item.rating)
            photo.albums = names
            photo.rendering = Rendering()
            do { try transfer(item, to: &photo) } catch { return -1 }
            if item.defaults {
                photo.classicNote = .init(changes: [], adapted: [], skipped: ["Lightroom’s default Detail settings"])
            } else if photo.classicNote?.applied == false { left += 1 }
            photos.append(photo)
            return Int32(names.count * 2 + (available ? 0 : 1))
        }
    }

    static func read(_ url: URL, known: [String: Bool], existing: [Photo]) throws -> Self {
        guard url.isFileURL, url.pathExtension.lowercased() == "lrcat" else { throw Failure("Choose a Lightroom Classic catalogue.") }
        let builder = Builder(known: known, existing: existing)
        var report = sg_classic_report()
        let reason = sg_classic_plan(url.path, FileManager.default.temporaryDirectory.path,
                                     Unmanaged.passUnretained(builder).toOpaque(), { context, row in
            Unmanaged<Builder>.fromOpaque(context!).takeUnretainedValue().append(row!.pointee)
        }, { _ in Task.isCancelled ? 1 : 0 }, &report)
        try Task.checkCancellation()
        if let reason { throw Failure(String(cString: reason)) }
        // Visit later catalogue entries first so the last version of an
        // online file wins, then present them in the original order.
        builder.photos.reverse()
        builder.updates.reverse()
        return Self(name: url.lastPathComponent, photos: builder.photos, updates: builder.updates,
                    partial: builder.partial, left: builder.left, report: report, offline: builder.offline)
    }
}
