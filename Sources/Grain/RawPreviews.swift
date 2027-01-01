import Compression
import CryptoKit
import Foundation
import GrainZig
import os

// One editable reduction per original. A saved Grid picture can be displayed
// as it stands, but this earlier frame can also take a different edit.
final class RawPreviews: Sendable {
    private let folder: URL
    private typealias Copy = (key: PreviewKey, stamp: FileStamp, frame: EngineFrame)
    private let state = OSAllocatedUnfairLock(initialState: (pressure: false, copy: Copy?.none))
    private static let writer = DispatchSemaphore(value: 1)
    // At most 2048² RGB16 pixels (24 MiB), plus the header and ProRAW gain map.
    private static let limit = 32 << 20
    // Allow for LZFSE framing, the original size and the checksum even
    // when noise leaves the pixels incompressible.
    private static let overhead = 64 << 10

    init(_ previews: URL) { folder = previews.appending(path: "Reductions", directoryHint: .isDirectory) }

    func memoryPressure(_ active: Bool) {
        state.withLock {
            $0.pressure = active
            if active { $0.copy = nil }
        }
    }

    // One checked copy, ready for an immediate edit without a disk write.
    func offer(_ frame: EngineFrame, for photo: Photo, stamp: FileStamp) {
        guard available, !stamp.coarseTimes else { return }
        let key = Imaging.key(photo, "loupe")
        state.withLock { if !$0.pressure { $0.copy = (key, stamp, frame) } }
    }

    private var available: Bool { !Task.isCancelled && !state.withLock { $0.pressure } }

    // Bind the checksum to both the verified original and the settings that
    // precede reduction. No paths or photography metadata in the filename.
    private func checksum(_ photo: Photo, _ noise: CameraNoise, _ stamp: FileStamp, _ bytes: Data) -> SHA256.Digest {
        let c = noise.colour, mix = noise.mix.map { "\($0.amount.bitPattern) \($0.masks) " } ?? ""
        let key = "\(photo.digest) \(photo.renderingVersion) \(c.amount.bitPattern) \(c.detail.bitPattern) \(c.smoothness.bitPattern) " + mix +
            "\(stamp.identity.device) \(stamp.identity.inode) \(stamp.size) \(stamp.seconds) \(stamp.nanos) \(stamp.changeSeconds) \(stamp.changeNanos)"
        var hash = SHA256()
        if photo.rawDecoder == "raw3" { hash.update(data: Data(photo.rawDecoder.utf8)) }
        hash.update(data: Data(key.utf8))
        hash.update(data: bytes)
        return hash.finalize()
    }

    private func file(_ photo: Photo) -> URL? {
        guard photo.edits.masks?.incomplete != true, photo.digest.utf8.count == 64, photo.digest.allSatisfy(\.isHexDigit) else { return nil }
        return folder.appending(path: photo.digest + ".frame")
    }

    /// `quick` also takes one that lacks nothing but Noise.
    func read(_ photo: Photo, stamp: FileStamp, quick: Bool = false) -> EngineFrame? {
        guard available, !stamp.placeholder, !stamp.coarseTimes, let url = file(photo) else { return nil }
        let wanted = photo.edits.cameraNoise, plain = CameraNoise(colour: wanted.colour)
        func fits(_ frame: EngineFrame) -> Bool { frame.holds(photo.edits) || quick && frame.plain(for: photo.edits) }
        if let copy = state.withLock({ $0.copy }), copy.stamp == stamp, copy.key == Imaging.key(photo, "loupe"),
           fits(copy.frame), (try? FileStamp(photo.url)) == stamp { return copy.frame }
        guard let data = try? Imaging.readCameraFile(url, limit: Self.limit + Self.overhead), data.count > 36 else { return nil }
        let bytes = data.dropLast(32)
        guard let noise = [wanted, plain].first(where: { checksum(photo, $0, stamp, bytes).elementsEqual(data.suffix(32)) }),
              available else { return nil }
        let count = Int(bytes.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) })
        guard count > 0, count <= Self.limit else { return nil }
        var buffer = Data(count: count + 1)
        let decoded = buffer.withUnsafeMutableBytes { output in
            bytes.withUnsafeBytes { input -> Int in
                guard let dst = output.bindMemory(to: UInt8.self).baseAddress,
                      let src = input.bindMemory(to: UInt8.self).baseAddress else { return 0 }
                return compression_decode_buffer(dst, output.count, src + 4, input.count - 4, nil, COMPRESSION_LZFSE)
            }
        }
        guard decoded == count, available, let frame = EngineFrame(restoring: &buffer, size: count, noise: noise), fits(frame),
              (try? FileStamp(photo.url)) == stamp else { return nil }
        return frame
    }

    // At most one outstanding foreground reduction across windows. Add
    // already bounds its readers and writes before accepting another photo.
    func save(_ frame: EngineFrame, for photo: Photo, stamp: FileStamp) {
        guard available, Self.writer.wait(timeout: .now()) == .success else { return }
        Task.detached(priority: .background) {
            defer { Self.writer.signal() }
            self.write(frame, for: photo, stamp: stamp)
        }
    }

    func write(_ source: EngineFrame, for photo: Photo, stamp: FileStamp) {
        // High ISO Loupe draws from the full frame. Reduce that same
        // decode before releasing it. Other RAWs already fit.
        guard available, !stamp.placeholder, !stamp.coarseTimes, source.repairs == nil,
              source.colour == photo.edits.rawColour, !source.staged, source.nativeEdge > 2048, let url = file(photo),
              let frame = try? source.reduced(edge: 2048), max(frame.width, frame.height) == 2048 else { return }
        let w = Int(frame.originalSize.width), h = Int(frame.originalSize.height)
        let size = sg_raw_store(frame.handle, w, h, nil, 0)
        guard size > 0, size <= Self.limit else { return }
        var plain = Data(count: size)
        let written = plain.withUnsafeMutableBytes {
            sg_raw_store(frame.handle, w, h, $0.bindMemory(to: UInt8.self).baseAddress, size)
        }
        guard written == size, available else { return }
        var data = Data(count: size + Self.overhead)
        let n = data.withUnsafeMutableBytes { output in
            plain.withUnsafeBytes { input -> Int in
                guard let dst = output.bindMemory(to: UInt8.self).baseAddress,
                      let src = input.bindMemory(to: UInt8.self).baseAddress else { return 0 }
                output.storeBytes(of: UInt32(size), as: UInt32.self)
                return compression_encode_buffer(dst + 4, output.count - 36, src, size, nil, COMPRESSION_LZFSE)
            }
        }
        guard n > 0, available, (try? FileStamp(photo.url)) == stamp else { return }
        data.count = n + 4
        data.append(contentsOf: checksum(photo, source.noise, stamp, data))
        try? SavedPreviews.saveExtra(data, named: url.lastPathComponent, in: folder.deletingLastPathComponent(), raw: true)
    }
}
