import Darwin
import Foundation

/// The command host opens the original relative to its authorised directory.
/// All inspection and rendering reads for the call use that open file.
package struct ScopedOriginal: Sendable {
    @TaskLocal package static var current: ScopedOriginal?

    let id = UUID()
    let url: URL
    let file: FileHandle
    package let stamp: FileStamp

    package init(_ url: URL, file: FileHandle) throws {
        self.url = url
        self.file = file
        stamp = try FileStamp(descriptor: file.fileDescriptor)
        guard !stamp.placeholder else { throw Failure("The original needs a local copy.") }
    }

    func require(_ source: URL) throws {
        guard source == url, try FileStamp(descriptor: file.fileDescriptor) == stamp else { throw Failure.changedOriginal }
    }

    func bytes(_ source: URL, limit: Int) throws -> Data {
        try require(source)
        guard lseek(file.fileDescriptor, 0, SEEK_SET) == 0 else { throw Failure("Cannot read the original.") }
        let bytes = try Imaging.readFile(file, limit: limit)
        try require(source)
        return bytes
    }
}
