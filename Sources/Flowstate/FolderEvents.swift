import CoreServices
import Foundation
import Grain

actor FolderEvents {
    private var stream: Stream?

    func watch(folders: Set<URL>, trees: [URL] = [], changed: @escaping @MainActor @Sendable () -> Void) {
        let paths = Set(folders.filter(\.isFileURL).map { PathKey($0.standardizedFileURL.path) })
        let roots = Set(trees.filter(\.isFileURL).map { PathKey($0.standardizedFileURL.path) })
        guard !Task.isCancelled else { return }
        stream = paths.isEmpty && roots.isEmpty ? nil : Stream(paths: paths, roots: roots, changed: changed)
    }

    func stop() {
        stream = nil
    }

    // Keep the non-Sendable CoreServices handle and its teardown together.
    // CoreServices retains the callback while its queue drains.
    private final class Stream {
        let ref: FSEventStreamRef

        init?(paths: Set<PathKey>, roots: Set<PathKey>, changed: @escaping @MainActor @Sendable () -> Void) {
            let callback = Callback(paths: paths, roots: roots, changed: changed)
            defer { withExtendedLifetime(callback) {} }
            var context = FSEventStreamContext()
            context.info = Unmanaged.passUnretained(callback).toOpaque()
            context.retain = { pointer in
                _ = Unmanaged<Callback>.fromOpaque(pointer!).retain()
                return pointer
            }
            context.release = { pointer in Unmanaged<Callback>.fromOpaque(pointer!).release() }
            let options = kFSEventStreamCreateFlagWatchRoot | kFSEventStreamCreateFlagFileEvents
            guard let stream = FSEventStreamCreate(nil, { _, info, count, rawPaths, flags, _ in
                guard let info else { return }
                let callback = Unmanaged<Callback>.fromOpaque(info).takeUnretainedValue()
                let paths = rawPaths.assumingMemoryBound(to: UnsafePointer<CChar>.self)
                for index in 0..<count where callback.matches(paths[index], flags[index]) {
                    Task { @MainActor in callback.changed() }
                    return
                }
            }, &context, paths.union(roots).map(\.value) as CFArray, FSEventStreamEventId(kFSEventStreamEventIdSinceNow),
               0.35, FSEventStreamCreateFlags(options)) else { return nil }
            FSEventStreamSetDispatchQueue(stream, DispatchQueue(label: "flowstate.folder-events", qos: .utility))
            guard FSEventStreamStart(stream) else {
                FSEventStreamInvalidate(stream)
                FSEventStreamRelease(stream)
                return nil
            }
            ref = stream
        }

        deinit {
            FSEventStreamStop(ref)
            FSEventStreamInvalidate(ref)
            FSEventStreamRelease(ref)
        }
    }

    private final class Callback: Sendable {
        let paths: Set<PathKey>
        let roots: Set<PathKey>
        let changed: @MainActor @Sendable () -> Void

        init(paths: Set<PathKey>, roots: Set<PathKey>, changed: @escaping @MainActor @Sendable () -> Void) {
            self.paths = paths
            self.roots = roots
            self.changed = changed
        }

        func matches(_ rawPath: UnsafePointer<CChar>, _ flags: FSEventStreamEventFlags) -> Bool {
            let rescan = kFSEventStreamEventFlagRootChanged | kFSEventStreamEventFlagMustScanSubDirs
            if flags & FSEventStreamEventFlags(rescan) != 0 { return true }
            let writes = kFSEventStreamEventFlagItemCreated | kFSEventStreamEventFlagItemRemoved
                | kFSEventStreamEventFlagItemRenamed | kFSEventStreamEventFlagItemModified
                | kFSEventStreamEventFlagItemChangeOwner | kFSEventStreamEventFlagItemInodeMetaMod
            guard flags & FSEventStreamEventFlags(writes) != 0 else { return false }
            // FSEvents is recursive. Compare direct parents, standardising the
            // directory rather than a possibly deleted file (/private/var vs /var).
            let parent = (String(cString: rawPath) as NSString).deletingLastPathComponent
            let directory = (parent as NSString).standardizingPath
            if paths.contains(PathKey(parent)) || paths.contains(PathKey(directory)) { return true }
            return roots.contains { directory.utf8.elementsEqual($0.value.utf8) || directory.utf8.starts(with: ($0.value + "/").utf8) }
        }
    }
}
