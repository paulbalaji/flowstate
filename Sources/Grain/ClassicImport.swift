import Foundation
import GrainZig

// The plan owns no file handles or source data after review begins.
package struct ClassicImport: Sendable {
    package let name: String
    package let photos: [Photo]
    package let updates: [Photo]
    package var count: Int { photos.count + updates.count }
    package let added, updated, total, complete, partial, left: PhotoCount
    package let report: sg_classic_report
    package let skippedFraming: [String]
    package let offline: [String: PhotoCount]

    private final class Builder {
        let known: [String: Bool]
        var paths: Set<PathKey>
        var files = Set<FileStamp.Identity>()
        var photos = [Photo](), updates = [Photo]()
        let existing: [Photo]
        var imported = [String: Int]()
        var original: Photo?
        var skippedFraming = Set<String>()
        var offline = [String: [Photo]]()
        let decoder = JSONDecoder()

        init(known: [String: Bool], existing: [Photo]) {
            self.known = known
            self.existing = existing
            paths = Set(existing.map(\.id))
            for (slot, photo) in existing.enumerated() {
                if Task.isCancelled { break }
                if photo.virtualCopy == nil, let stamp = try? FileStamp(photo.url) { files.insert(stamp.identity) }
                if let id = photo.classicID { imported[id] = slot }
            }
        }

        // Consume the current state while the SQLite row is borrowed.
        // Neither the literal table nor its syntax tree survives review.
        func transfer(_ item: sg_classic_item, to photo: inout Photo) throws {
            let tag = photo.exifOrientation ?? photo.orientationRead
            let turns = item.orientation > 0 ? tag.map { Int(sg_classic_turns(Int32($0), item.orientation)) } ?? 0 : 0
            guard turns >= 0 else {
                skippedFraming.insert("Mirrored orientation")
                photo.classicNote = .init(changes: [], adapted: [], skipped: ["All edits (mirrored orientation)"])
                return
            }
            try settings(item, turns: turns, to: &photo)
            guard turns > 0 else { return }
            if photo.edits.turns != turns {
                // Classic may store just the turn, without any Develop settings.
                var turned = photo.edits
                turned.turns = turns
                photo.edits = photo.edits.receiving(turned, upright: photo.uprightSize).edits
            }
            let note = photo.classicNote
            photo.classicNote = .init(changes: ["Rotation"] + (note?.changes ?? []),
                                      adapted: note?.adapted ?? [], skipped: note?.skipped ?? [])
        }

        func settings(_ item: sg_classic_item, turns: Int, to photo: inout Photo) throws {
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
            // A current Classic record is complete. An absent Colour
            // noise reduction amount here means zero, even on a RAW.
            var candidate = photo
            candidate.edits = Edits()
            let change = preset.applying(to: candidate, catalogueTurns: turns)
            let (used, ignored) = preset.support(omitting: change.omitted)
            let skipped = Preset.labels(ignored)
            skippedFraming.formUnion(Preset.labels(ignored.filter { $0.hasPrefix("Perspective") || $0 == "Crop" }))
            guard !used.isEmpty else {
                photo.classicNote = .init(changes: [], adapted: [], skipped: skipped)
                return
            }
            photo.edits = change.edits
            let groups = photo.edits.modifiedGroups
            let changes = EditGroup.allCases.filter { groups.contains($0) && $0 != .profile }.map(\.title)
            let adapted = [preset.adaptedProfile, preset.transformInCrop ? "Transform as a crop" : nil].compactMap { $0 }
            photo.classicNote = .init(changes: changes.isEmpty && adapted.isEmpty ? Preset.labels(used) : changes,
                                      adapted: adapted, skipped: skipped)
        }

        // Rows arrive in reverse order, each original followed by its copies.
        // Save the new original last so it leads its family after reversal.
        func finishOriginal() {
            if let original, let id = original.classicID, known[id] == nil { photos.append(original) }
            original = nil
        }

        func append(_ item: sg_classic_item) -> Int32 {
            let source = String(cString: item.id)
            if let master = item.master {
                guard original?.classicID == String(cString: master), original?.virtualCopy == nil else { return -3 }
            } else {
                finishOriginal()
                if known[source] != nil, let slot = imported[source] { original = existing[slot] }
            }
            if let edited = known[source] {
                guard !edited, item.settings != nil, let slot = imported[source] else { return -2 }
                var photo = existing[slot]
                guard photo.edits == photo.initialEdits else { return -2 }
                do { try transfer(item, to: &photo) } catch { return -1 }
                guard photo.classicNote?.applied == true else { return -2 }
                updates.append(photo)
                return -4
            }
            let data = Data(bytes: item.albums, count: strlen(item.albums))
            guard let names = try? decoder.decode(Set<String>.self, from: data),
                  names.allSatisfy({ !$0.utf8.contains(0) }) else { return -1 }
            var photo: Photo
            let available: Bool
            if item.master != nil, let original {
                photo = original.copyVersion()
                photo.copyName = item.name.map { String(cString: $0) }
                photo.classicID = source
                photo.classicNote = nil
                available = (try? FileStamp(photo.url))?.placeholder == false
            } else {
                let path = String(cString: item.path)
                let url = URL(fileURLWithPath: path, isDirectory: false)
                guard url.path == path, Imaging.extensions.contains(url.pathExtension.lowercased()) else { return -3 }
                guard !paths.contains(PathKey(url.path)) else { return -2 }
                let stamp = try? FileStamp(url)
                if let stamp, files.contains(stamp.identity) { return -6 }
                available = stamp?.placeholder == false
                let capture = String(cString: item.capture)
                photo = Photo(url: url, digest: UUID().uuidString, width: max(1, Int(item.width)),
                              height: max(1, Int(item.height)), camera: "", lens: "", capture: capture,
                              settings: "", correctable: false)
                photo.classicID = source
                photo.pending = Photo.Pending(stamp: available ? stamp : nil, credit: "", capture: capture)
                if available {
                    let match = photo.classicMatch(url)
                    guard match.matches else { return -5 }
                    photo.orientationRead = match.orientation
                }
                paths.insert(photo.id)
                if let stamp { files.insert(stamp.identity) }
            }
            if !available {
                let parts = photo.url.pathComponents
                let volume = parts.count > 2 && parts[1] == "Volumes" ? parts[2] : "This Mac"
                offline[volume, default: []].append(photo)
            }
            photo.flag = item.pick == 1 ? .pick : item.pick == -1 ? .reject : .none
            photo.rating = Int(item.rating)
            photo.albums = names
            photo.edits = photo.initialEdits
            photo.rendering = Rendering()
            do { try transfer(item, to: &photo) } catch { return -1 }
            if item.master == nil { original = photo } else { photos.append(photo) }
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
        builder.finishOriginal()
        builder.photos.reverse()
        builder.updates.reverse()
        let all = builder.photos + builder.updates
        let applied = all.filter { $0.classicNote?.applied == true }
        return Self(name: url.lastPathComponent, photos: builder.photos, updates: builder.updates,
                    added: PhotoCount(builder.photos), updated: PhotoCount(builder.updates), total: PhotoCount(all),
                    complete: PhotoCount(applied.filter { $0.classicNote?.skipped.isEmpty == true }),
                    partial: PhotoCount(applied.filter { $0.classicNote?.skipped.isEmpty == false }),
                    left: PhotoCount(all.filter { $0.classicNote?.applied == false }), report: report,
                    skippedFraming: builder.skippedFraming.sorted(), offline: builder.offline.mapValues { PhotoCount($0) })
    }
}
