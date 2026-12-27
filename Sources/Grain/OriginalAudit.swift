import CryptoKit
import Foundation
import GrainZig

package enum OriginalIssue: Sendable, Equatable {
    case offline, changed, unreadable, unfinished
}

// This disposable index never authorises a relink or export. Those operations
// still verify the chosen bytes independently of the displayed status.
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

    package func review(_ photos: [Photo], verifyAll: Bool = false,
                        preliminary: (@MainActor @Sendable ([URL: OriginalIssue]) -> Void)? = nil) async throws
        -> (issues: [URL: OriginalIssue], updates: [URL: Update]) {
        var updates = [URL: Update]()
        try Task.checkCancellation()
        if known == nil {
            known = (try? JSONDecoder().decode([CacheKey: String].self, from: Data(contentsOf: file))) ?? [:]
        }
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
                let device = stamp.identity.device
                if !stamp.placeholder && volumes[device] == nil {
                    let fresh = URL(fileURLWithPath: url.path, isDirectory: false)
                    volumes[device] = (try? fresh.resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString) ?? ""
                }
                let key = CacheKey(stamp: stamp, volume: volumes[device] ?? "")
                let receipt = receipts[url]
                let previous = receipt?.stamp == stamp ? receipt?.hash : (key.volume.isEmpty ? nil : known?[key])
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
                if photo.format == "DNG", key.stamp.size <= Imaging.originalLimit {
                    let file = try FolderDiscovery.openLocal(url)
                    defer { try? file.close() }
                    guard try FileStamp(descriptor: file.fileDescriptor) == key.stamp,
                          let data = try file.read(upToCount: Int(key.stamp.size) + 1), data.count == key.stamp.size
                    else { throw Failure.changedOriginal }
                    actual = PreviewKey.hex(SHA256.hash(data: data))
                    let needsBaseline = actual == expected && photo.dngDigest == nil
                    let canCompare = actual != expected && photo.dngDigest != nil
                    if needsBaseline || canCompare, let picture = Imaging.dngDigest(url, data),
                       actual == expected || picture == photo.dngDigest {
                        guard let current = try key.stamp.refreshed(url, digest: actual, file: file) else {
                            results[url] = .unreadable
                            continue
                        }
                        updates[url] = Update(photo, actual, picture, current)
                        // Until the catalogue commits this change, a cancelled or deferred
                        // batch must be able to propose it again on the next pass.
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
            known = verified
            try? JSONEncoder().encode(verified).write(to: file, options: .atomic)
        }
        return (results, updates)
    }
}
