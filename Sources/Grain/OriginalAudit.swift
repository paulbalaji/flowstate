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

    package struct PhoneColour: Sendable {
        package static let verified = Notification.Name("flowstate.verifiedPhoneColour")
        package let digest: String
        package let available: Bool

        static func publish(_ photo: Photo, _ bytes: Data) {
            guard photo.pendingPhoneColour, let available = photo.phoneColour(bytes) else { return }
            Self(digest: photo.digest, available: available).publish()
        }

        func publish() {
            NotificationCenter.default.post(name: Self.verified, object: self)
        }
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
        package let old, new: String
        package let picture: String?
        package let clock: Data?
        let stamp: FileStamp?

        init(_ photo: Photo, _ digest: String, _ picture: String?, _ clock: Data?, _ stamp: FileStamp?) {
            url = photo.url
            old = photo.digest
            new = digest
            self.picture = picture
            self.clock = clock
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

    /// Match the current stamp against Add or the last completed audit without reading the original again.
    package func intact(_ photos: [Photo]) -> [URL: FileStamp] {
        let known = load()
        var volumes = [dev_t: String](), found = [URL: FileStamp]()
        for photo in photos {
            guard let stamp = try? FileStamp(photo.url) else { continue }
            let key = Self.key(photo.url, stamp, &volumes)
            if !key.volume.isEmpty, previousHash(photo.url, key, known) == photo.digest { found[photo.url] = stamp }
        }
        return found
    }

    package func review(_ photos: [Photo], verifyAll: Bool = false,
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
            do {
                let actual: String
                if photo.isRaw, key.stamp.size <= Imaging.originalLimit,
                   verifyAll || photo.rawClock != nil || photo.format == "DNG" {
                    let file = try FolderDiscovery.openLocal(url)
                    defer { try? file.close() }
                    guard try FileStamp(descriptor: file.fileDescriptor) == key.stamp,
                          let data = try file.read(upToCount: Int(key.stamp.size) + 1), data.count == key.stamp.size
                    else { throw Failure.changedOriginal }
                    actual = PreviewKey.hex(SHA256.hash(data: data))
                    guard let current = try key.stamp.refreshed(url, digest: actual, file: file) else {
                        results[url] = .unreadable
                        continue
                    }
                    if photo.matchesOriginal(data, hash: actual) {
                        PhoneColour.publish(photo, data)
                        let clock = photo.rawClock ?? (verifyAll ? photo.clockProof(data) : nil)
                        let picture = photo.dngDigest ?? Imaging.dngDigest(url, data)
                        if clock != photo.rawClock || picture != photo.dngDigest {
                            updates[url] = Update(photo, expected, picture, clock, current)
                        } else {
                            verified[CacheKey(stamp: current, volume: key.volume)] = expected
                        }
                        continue
                    }
                    // A third-party DNG rewrite may move every offset. Replace
                    // the clock proof only after the existing picture check.
                    if let picture = photo.dngDigest, Imaging.dngDigest(url, data) == picture {
                        let clock = verifyAll || photo.rawClock != nil ? photo.clockProof(data) : nil
                        updates[url] = Update(photo, actual, picture, clock, current)
                        continue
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
        receipts.removeAll()
        if known != verified {
            self.known = verified
            try? JSONEncoder().encode(verified).write(to: file, options: .atomic)
        }
        return (results, updates)
    }
}
