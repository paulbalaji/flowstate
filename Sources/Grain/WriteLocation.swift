import Foundation
import GrainZig
import os

// Remember the volume while it is mounted. After ejection even the same
// path may refer to a folder on the startup disk.
struct WriteLocation: Codable, Sendable {
    let folder: URL
    private let volume: URL?
    private let name: String
    let uuid: String?

    init(_ folder: URL) {
        self.folder = folder
        let values = try? folder.resourceValues(forKeys: [.volumeNameKey, .volumeURLKey, .volumeUUIDStringKey])
        uuid = values?.volumeUUIDString
        let path = folder.pathComponents
        let external = path.count >= 3 && path[1] == "Volumes" ? URL(filePath: "/Volumes/" + path[2]) : nil
        volume = values?.volume ?? external
        name = values?.volumeName ?? external?.lastPathComponent ?? folder.lastPathComponent
    }

    // Ejecting a drive can leave a writable mount folder on another disk.
    // Fetch fresh values, since the URL caches its original volume.
    var disconnected: Bool {
        guard let volume, volume.path != "/" else { return false }
        let disk = mounted
        return disk == nil || (uuid != nil && disk?.volumeUUIDString != uuid)
    }

    private var mounted: URLResourceValues? {
        guard let volume, let disk = try? URL(fileURLWithPath: volume.path).resourceValues(forKeys: [.isVolumeKey, .volumeUUIDStringKey]),
              disk.isVolume == true else { return nil }
        return disk
    }

    // Without an identifier, another drive could be using the same path.
    var reconnected: Bool { uuid != nil && !disconnected }

    func projectFailure(_ db: OpaquePointer?) -> Failure {
        let message = String(cString: sg_project_error(db))
        let code = sg_project_errno(db)
        return Failure(reason(code, underlying: message, .project) ?? message)
    }

    func mergeFailure(_ error: Error) -> String { failure(error, .merge) }
    func exportFailure(_ error: Error) -> String { failure(error, .export) }

    private func failure(_ error: Error, _ work: Work) -> String {
        // A project failure already refers to its own volume.
        if error is Failure { return error.localizedDescription }
        return reason(Self.writeCode(error), underlying: (error as NSError).description, work) ?? error.localizedDescription
    }

    static func writeCode(_ error: Error) -> Int32 {
        let native = error as NSError
        let cause = native.userInfo[NSUnderlyingErrorKey] as? NSError ?? native
        var code = cause.domain == NSPOSIXErrorDomain ? Int32(cause.code) : 0
        if let cocoa = error as? CocoaError {
            switch cocoa.code {
            case .fileWriteOutOfSpace: code = ENOSPC
            case .fileWriteNoPermission: code = EACCES
            case .fileWriteVolumeReadOnly: code = EROFS
            default: break
            }
        }
        return code
    }

    private enum Work { case project, export, merge }

    private func reason(_ code: Int32, underlying: String, _ work: Work) -> String? {
        let project = work == .project
        let problem: String
        // SQLite may omit errno for a failed journal open.
        var space = statfs()
        // A project write can fail on the workspace actor. Use its saved
        // volume name and SQLite errno there, never probe the drive again.
        let probe = !Thread.isMainThread
        if code == ENODEV || code == ENXIO || (probe && disconnected) {
            // A remount can change a FAT32 identifier or leave a stale
            // folder handle even when the drive has the same identifier.
            problem = !project && probe && mounted != nil
                ? "“\(name)” was disconnected. " + (work == .export ? "Start the export again." : "Merge the photos again.")
                : "“\(name)” is disconnected. Reconnect it and try again."
        } else if code == ENOSPC || code == EDQUOT || (probe && project && statfs(folder.path, &space) == 0 && space.f_bavail == 0) {
            problem = "“\(name)” is full. Free up space and try again."
        } else if code == EACCES || code == EPERM || code == EROFS {
            problem = "Can’t write to “\(folder.lastPathComponent)” on “\(name)”. Check write permissions" + (work == .merge ? "." : " or choose another folder.")
        } else if code == ENAMETOOLONG, work == .export {
            problem = "The file name is too long. Choose a short prefix for the exported files."
        } else {
            return nil
        }
        Logger(subsystem: "com.paulbalaji.flowstate", category: "Storage")
            .error("Write to \(folder.path) failed (errno \(code)): \(underlying)")
        return problem + (project ? " Your previous edits are safe. No partial changes were saved." :
                                      " Originals are safe. No partial file was \(work == .export ? "exported" : "saved").")
    }
}
