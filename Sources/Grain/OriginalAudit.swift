import CryptoKit
import Foundation
import GrainZig

package enum OriginalIssue: Sendable, Equatable {
    case offline, changed, unreadable, unfinished
}

// This disposable index never authorises a relink or export. Those operations
// still verify the chosen bytes independently of the displayed status. Import
// uses it to tell which originals are still the files that were imported.
package actor OriginalAudit {
    // A different volume can inherit the old device number after a remount.
    private struct CacheKey: Codable, Hashable {
        let stamp: FileStamp
        let volume: String
    }

    private let file: URL
    private var known: [CacheKey: String]?

    package typealias Receipts = [URL: (stamp: FileStamp, hash: String)]
    private var receipts: Receipts

    package init(cache: URL, project: URL? = nil, receipts: Receipts = [:]) {
        self.receipts = receipts
        let digest = SHA256.hash(data: Data((project?.path ?? "").utf8))
        let key = digest.prefix(12).map { String(format: "%02x", $0) }.joined()
        file = cache.appending(path: "Originals-\(key).json")
    }

    package struct Orientation: Sendable {
        package static let verified = Notification.Name("flowstate.verifiedOrientation")
        package let url: URL
        package let digest: String
        package let value: Int

        func publish() { NotificationCenter.default.post(name: Self.verified, object: self) }
    }

    package static let baseline = Notification.Name("flowstate.verifiedDNG")

    package struct Update: Sendable {
        package let url: URL
        package let old, new, picture: String
        let stamp: FileStamp?

        init(_ photo: Photo, _ digest: String, _ picture: String, _ stamp: FileStamp?) {
            url = photo.url
            old = photo.digest
            new = digest
            self.picture = picture
            self.stamp = stamp
        }
    }

    private func load() -> [CacheKey: String] {
        if let known { return known }
        let saved = (try? JSONDecoder().decode([CacheKey: String].self, from: Data(contentsOf: file))) ?? [:]
        known = saved
        return saved
    }

    private static func key(_ url: URL, _ stamp: FileStamp, _ volumes: inout [dev_t: String]) -> CacheKey {
        let device = stamp.identity.device
        if !stamp.placeholder && volumes[device] == nil {
            let fresh = URL(fileURLWithPath: url.path, isDirectory: false)
            volumes[device] = (try? fresh.resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString) ?? ""
        }
        return CacheKey(stamp: stamp, volume: volumes[device] ?? "")
    }

    private func previousHash(_ url: URL, _ key: CacheKey, _ known: [CacheKey: String]) -> String? {
        if let receipt = receipts[url], receipt.stamp == key.stamp { return receipt.hash }
        return key.volume.isEmpty ? nil : known[key]
    }

    /// How large each original was when it was last here, by contents.
    func sizes() -> [String: Int64] {
        var found = [String: Int64]()
        for (key, hash) in load() { found[hash] = key.stamp.size }
        for receipt in receipts.values { found[receipt.hash] = receipt.stamp.size }
        return found
    }

    package typealias Checked = [URL: (stamp: FileStamp, intact: Bool?)]

    /// Match the current stamp against Add or the last completed audit without reading the original again. `intact` is nil if
    /// nobody has read the original since the file last changed, or if its drive can’t be told from another.
    package func checked(_ photos: [Photo]) -> Checked {
        let known = load()
        var volumes = [dev_t: String](), found = Checked()
        for photo in photos {
            guard let stamp = try? FileStamp(photo.url) else { continue }
            let key = Self.key(photo.url, stamp, &volumes)
            found[photo.url] = (stamp, key.volume.isEmpty ? nil : previousHash(photo.url, key, known).map { $0 == photo.digest })
        }
        return found
    }

    package func review(_ photos: [Photo], verifyAll: Bool = false, engine: EngineQueue? = nil,
                        preliminary: (@MainActor @Sendable ([URL: OriginalIssue]) -> Void)? = nil) async throws
        -> (issues: [URL: OriginalIssue], updates: [URL: Update]) {
        var updates = [URL: Update]()
        try Task.checkCancellation()
        let known = load()
        var seen = Set<URL>(), results = [URL: OriginalIssue]()
        var verified = [CacheKey: String]()
        var pending = [(Int, CacheKey)]()
        var volumes = [dev_t: String]()
        for (slot, photo) in photos.enumerated() {
            try Task.checkCancellation()
            let url = photo.url
            guard seen.insert(url).inserted else { continue }
            if photo.needsDetails { results[url] = photo.pendingStamp == nil ? .offline : .unfinished; continue }
            do {
                guard let stamp = try FileStamp(url) else { results[url] = .offline; continue }
                engine?.checked(url, unless: stamp)
                let key = Self.key(url, stamp, &volumes)
                let previous = previousHash(url, key, known)
                switch sg_check_original(stamp.placeholder, verifyAll, previous != nil, previous == photo.digest) {
                case SG_ORIGINAL_OFFLINE: results[url] = .offline
                case SG_ORIGINAL_HASH: pending.append((slot, key))
                case SG_ORIGINAL_AVAILABLE: verified[key] = previous
                case SG_ORIGINAL_CHANGED:
                    verified[key] = previous
                    results[url] = .changed
                default: preconditionFailure("Unknown original action")
                }
            } catch { results[url] = .unreadable }
        }
        // Missing paths should be visible before a cold library finishes hashing.
        if !pending.isEmpty, let preliminary { await preliminary(results) }
        for (slot, key) in pending {
            let photo = photos[slot]
            let url = photo.url, expected = photo.digest
            try Task.checkCancellation()
            defer { if results[url] == nil && !Task.isCancelled { engine?.checked(url) } }
            do {
                let actual: String
                if photo.isRaw, key.stamp.size <= Imaging.originalLimit(url) {
                    let file = try FolderDiscovery.openLocal(url)
                    defer { try? file.close() }
                    guard try FileStamp(descriptor: file.fileDescriptor) == key.stamp else { throw Failure.changedOriginal }
                    // Most files are as they were. Only the others are read whole.
                    if photo.dngDigest != nil || photo.format != "DNG", try Imaging.digest(file) == expected,
                       let current = try key.stamp.refreshed(url, digest: expected, file: file) {
                        verified[CacheKey(stamp: current, volume: key.volume)] = expected
                        continue
                    }
                    try file.seek(toOffset: 0)
                    let data = try Imaging.readFile(file, limit: Int(key.stamp.size))
                    guard data.count == key.stamp.size else { throw Failure.changedOriginal }
                    actual = PreviewKey.hex(SHA256.hash(data: data))
                    guard let current = try key.stamp.refreshed(url, digest: actual, file: file) else {
                        results[url] = .unreadable
                        continue
                    }
                    var original = OriginalFile(url: url, data: data, hash: actual)
                    switch original.match(photo) {
                    case .same:
                        if photo.dngDigest == nil, let picture = original.picture {
                            updates[url] = Update(photo, expected, picture, current)
                        } else {
                            verified[CacheKey(stamp: current, volume: key.volume)] = expected
                        }
                        continue
                    case .metadata(let picture):
                        updates[url] = Update(photo, actual, picture, current)
                        continue
                    case .different, .uncertain: break
                    }
                } else {
                    actual = try verified[key] ?? Imaging.digest(url)
                }
                guard let current = try key.stamp.refreshed(url, digest: actual) else { results[url] = .unreadable; continue }
                verified[CacheKey(stamp: current, volume: key.volume)] = actual
                if actual != expected { results[url] = .changed }
            } catch {
                try Task.checkCancellation()
                results[url] = FileManager.default.fileExists(atPath: url.path) ? .unreadable : .offline
            }
        }
        try Task.checkCancellation()
        // Import asks for the size of an original whose drive is away. Without a volume, its stamp proves nothing later.
        let away = Set(photos.lazy.filter { results[$0.url] == .offline }.map(\.digest))
        if !away.isEmpty {
            for (key, hash) in known where away.contains(hash) { verified[CacheKey(stamp: key.stamp, volume: "")] = hash }
            for receipt in receipts.values where away.contains(receipt.hash) { verified[CacheKey(stamp: receipt.stamp, volume: "")] = receipt.hash }
        }
        receipts.removeAll()
        if known != verified {
            self.known = verified
            try? JSONEncoder().encode(verified).write(to: file, options: .atomic)
        }
        return (results, updates)
    }
}
