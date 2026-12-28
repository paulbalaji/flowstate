import Compression
import CryptoKit
import Darwin
import Foundation
import GrainZig
import os

// One editable reduction per original. A saved Grid picture can be displayed
// as it stands, but this earlier frame can also take a different edit.
final class RawPreviews: Sendable {
    private let folder: URL
    private let pressure = OSAllocatedUnfairLock(initialState: false)
    private static let writer = DispatchSemaphore(value: 1)
    private static let limit = 10_000_000
    private static let capacity = 5_000_000_000

    init(_ previews: URL) { folder = previews.appending(path: "Reductions", directoryHint: .isDirectory) }

    func memoryPressure(_ active: Bool) { pressure.withLock { $0 = active } }

    private var available: Bool { !Task.isCancelled && !pressure.withLock { $0 } }

    // Bind the checksum to both the verified original and the settings that
    // precede reduction. No paths or photography metadata in the filename.
    private func checksum(_ photo: Photo, _ stamp: FileStamp, _ bytes: Data) -> SHA256.Digest {
        let c = photo.edits.rawColour
        let key = "\(photo.digest) \(photo.renderingVersion) \(c.amount.bitPattern) \(c.detail.bitPattern) \(c.smoothness.bitPattern) " +
            "\(stamp.identity.device) \(stamp.identity.inode) \(stamp.size) \(stamp.seconds) \(stamp.nanos) \(stamp.changeSeconds) \(stamp.changeNanos)"
        var hash = SHA256()
        hash.update(data: Data(key.utf8))
        hash.update(data: bytes)
        return hash.finalize()
    }

    private func file(_ photo: Photo) -> URL? {
        guard photo.digest.utf8.count == 64, photo.digest.allSatisfy(\.isHexDigit) else { return nil }
        return folder.appending(path: photo.digest + ".frame")
    }

    func read(_ photo: Photo, stamp: FileStamp) -> EngineFrame? {
        guard available, !stamp.placeholder, !stamp.coarseTimes, let url = file(photo),
              let data = try? Imaging.readCameraFile(url, limit: Self.limit), data.count > 36 else { return nil }
        let bytes = data.dropLast(32)
        guard checksum(photo, stamp, bytes).elementsEqual(data.suffix(32)), available else { return nil }
        let count = Int(bytes.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) })
        guard count > 0, count <= 26_000_000 else { return nil }
        var buffer = Data(count: count + 1)
        let decoded = buffer.withUnsafeMutableBytes { output in
            bytes.withUnsafeBytes { input -> Int in
                guard let dst = output.bindMemory(to: UInt8.self).baseAddress,
                      let src = input.bindMemory(to: UInt8.self).baseAddress else { return 0 }
                return compression_decode_buffer(dst, output.count, src + 4, input.count - 4, nil, COMPRESSION_LZFSE)
            }
        }
        guard decoded == count, available, let frame = EngineFrame(restoring: &buffer, size: count, colour: photo.edits.rawColour),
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
              source.colour == photo.edits.rawColour, source.nativeEdge > 2048, let url = file(photo),
              let frame = try? source.reduced(edge: 2048), max(frame.width, frame.height) == 2048 else { return }
        let w = Int(frame.originalSize.width), h = Int(frame.originalSize.height)
        let size = sg_raw_store(frame.handle, w, h, nil, 0)
        guard size > 0 else { return }
        var plain = Data(count: size)
        let written = plain.withUnsafeMutableBytes {
            sg_raw_store(frame.handle, w, h, $0.bindMemory(to: UInt8.self).baseAddress, size)
        }
        guard written == size, available else { return }
        var data = Data(count: Self.limit)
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
        data.append(contentsOf: checksum(photo, stamp, data))
        // Never prune through a linked preview folder. The catalogue may
        // have moved to another drive since the reduction began.
        let flags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
        let parent = open(folder.deletingLastPathComponent().path, flags)
        guard parent >= 0 else { return }
        defer { close(parent) }
        guard mkdirat(parent, folder.lastPathComponent, 0o700) == 0 || errno == EEXIST else { return }
        let directory = openat(parent, folder.lastPathComponent, flags)
        guard directory >= 0 else { return }
        defer { close(directory) }
        do {
            try data.write(to: url, options: .atomic)
            try trim(directory)
        } catch { return }
    }

    private func trim(_ directory: Int32) throws {
        let names = try FileManager.default.contentsOfDirectory(atPath: folder.path)
        guard names.count > Self.capacity / Self.limit else { return }
        var total = 0, files = [(String, timespec, Int)]()
        for name in names where name.hasSuffix(".frame") && name.utf8.count == 70 {
            var info = stat()
            guard name.prefix(64).allSatisfy(\.isHexDigit),
                  fstatat(directory, name, &info, AT_SYMLINK_NOFOLLOW) == 0,
                  info.st_mode & S_IFMT == S_IFREG else { continue }
            total += Int(info.st_size)
            files.append((name, info.st_mtimespec, Int(info.st_size)))
        }
        guard total > Self.capacity else { return }
        files.sort { ($0.1.tv_sec, $0.1.tv_nsec) < ($1.1.tv_sec, $1.1.tv_nsec) }
        for (name, _, size) in files {
            if unlinkat(directory, name, 0) == 0 { total -= size }
            if total <= Self.capacity { break }
        }
    }
}
