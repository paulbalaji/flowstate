import CryptoKit
import Foundation
import GrainZig

// The one answer to what happens to lens distortion, vignetting and chromatic
// aberration. It comes from the original, never from an installed lens profile.
package enum LensCorrections: Equatable, Sendable {
    case found(carried: [String], applied: [String])
    case unreadable
    case offline
    case notRAW

    package init(_ url: URL) {
        guard Imaging.raw.contains(url.pathExtension.lowercased()) else { self = .notRAW; return }
        guard let data = Self.original(url) else {
            // Connecting the drive again doesn't help with a RAW that is too large to read.
            self = (try? FileStamp(url))?.size ?? 0 > Imaging.originalLimit(url) ? .unreadable : .offline
            return
        }
        guard let result = Self.read(data) else { self = .unreadable; return }
        func names(_ set: sg_lens_set) -> [String] {
            [(set.distortion, "distortion"), (set.vignetting, "vignetting"), (set.chromatic, "chromatic aberration")]
                .filter(\.0).map(\.1)
        }
        self = .found(carried: names(result.carried), applied: names(result.applied))
    }

    package func summary(for profile: Profile) -> String {
        switch self {
        case .notRAW: return "Automatic lens corrections need the original RAW file. You can adjust this photo manually."
        case .offline: return "Connect the original to see its lens corrections."
        case .unreadable: return "flowstate can’t read lens corrections from this file."
        case .found(let carried, let applied):
            guard !carried.isEmpty else { return "This file has no lens corrections." }
            let done = applied, missing = carried.filter { !done.contains($0) }
            var parts = [String]()
            if !done.isEmpty { parts.append("Corrects \(Self.list(done)).") }
            if !missing.isEmpty {
                let names = Self.list(missing)
                parts.append(names.prefix(1).uppercased() + names.dropFirst() + (missing.count == 1 ? " isn’t" : " aren’t") + " corrected yet.")
            }
            return parts.joined(separator: " ")
        }
    }

    private static func list(_ names: [String]) -> String {
        names.count < 2 ? names.joined() : names.dropLast().joined(separator: ", ") + " and " + names[names.count - 1]
    }

    package static func original(_ url: URL) -> Data? {
        guard let stamp = try? FileStamp(url), !stamp.placeholder else { return nil }
        // Never map it. The drive can go away, and then a look at a missing page ends the app.
        return try? Imaging.readCameraFile(url, limit: Imaging.originalLimit(url))
    }

    static func read(_ data: Data) -> sg_lens_corrections? {
        data.withUnsafeBytes { bytes in
            var result = sg_lens_corrections()
            let status = sg_read_lens_corrections(bytes.bindMemory(to: UInt8.self).baseAddress, bytes.count, &result)
            return status == 0 ? result : nil
        }
    }
}

extension Imaging {
    // Whether the original carries an adjustable correction.
    package static func supportsLensCorrection(_ url: URL) -> Bool {
        guard raw.contains(url.pathExtension.lowercased()), let data = LensCorrections.original(url) else { return false }
        return LensCorrections.read(data)?.adjustable == true
    }

    // Only DNG and NEF can require a correction. An unavailable source leaves
    // the result unknown.
    static func requiredLensWarp(_ url: URL, expected: String?) -> Bool? {
        guard ["dng", "nef"].contains(url.pathExtension.lowercased()) else { return false }
        guard let data = LensCorrections.original(url) else { return nil }
        // Only cache metadata for a legacy record if these are still its original bytes.
        if let expected {
            let actual = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
            guard actual == expected else { return nil }
        }
        return LensCorrections.read(data)?.required ?? false
    }
}
