import Foundation
import ImageIO
import os

// All projects, including their independent export and preview actors, share
// this queue. The canvas can always start ahead of a batch.
package struct PhotoBudget {
    package enum Work: Int { case screen, grid, batch, preview }

    private static let headroom: UInt64 = 400_000_000

    static func exportWorkers(_ largest: Double, memory: UInt64) -> Int {
        let bytes = max(64e6, largest * Imaging.bytesPerPixel)
        return min(3, max(1, Int(Double(limit(memory) - headroom) / bytes)))
    }

    package static func limit(_ memory: UInt64) -> UInt64 {
        switch memory >> 30 {
        case 36...: 12_000_000_000
        case 24...: 8_000_000_000
        case 16...: 5_000_000_000
        default: 2_500_000_000
        }
    }

    private struct Request {
        let id: UUID
        let work: Work
        let bytes, limit: UInt64
        let turn: CheckedContinuation<Bool, Never>
    }
    private static let shared: OSAllocatedUnfairLock<PhotoBudget> = {
        let lock = OSAllocatedUnfairLock(initialState: PhotoBudget())
        for name in [ProcessInfo.thermalStateDidChangeNotification, .NSProcessInfoPowerStateDidChange] {
            _ = NotificationCenter.default.addObserver(forName: name, object: nil, queue: nil) { _ in
                update { _ in }
            }
        }
        return lock
    }()
    private var waiting = [Request]()
    private var running = 0
    private var reserved: UInt64 = 0
    private var pressure = false
    private var screens = 0
    private var places = [UUID: Place]()

    private enum Stage { case working, reading, left }
    private struct Place {
        let screen: Bool
        var cost: UInt64
        var stage = Stage.working
    }

    // For checks.
    package static var counts: (screens: Int, running: Int, waiting: Int, reserved: UInt64) {
        shared.withLock { ($0.screens, $0.running, $0.waiting.count, $0.reserved) }
    }

    static var drawingScreen: Bool { shared.withLock { $0.screens != 0 } }

    // A pan can keep part or all of its linear frame after the draw ends.
    static func detail(from previous: UInt64, to current: UInt64) {
        guard previous != current else { return }
        update { $0.reserved = $0.reserved - previous + current }
    }

    package static func memoryPressure(_ low: Bool) {
        update { $0.pressure = low }
    }

    // Cancellation takes the Swift task lock before ours. Resuming a task
    // can take its lock, so always release ours before waking any waiter.
    private static func update<T: Sendable>(_ change: @Sendable (inout PhotoBudget) -> T) -> T {
        let (result, ready) = shared.withLock { queue in
            let result = change(&queue)
            return (result, queue.admit())
        }
        for request in ready { request.turn.resume(returning: true) }
        return result
    }

    private mutating func admit() -> [Request] {
        guard screens == 0, !waiting.isEmpty else { return [] }
        var ready = [Request]()
        let mac = ProcessInfo.processInfo
        let serial = pressure || mac.isLowPowerModeEnabled || mac.thermalState.rawValue >= ProcessInfo.ThermalState.serious.rawValue
        let slots = serial ? 1 : max(1, mac.activeProcessorCount / 2)
        var usage = rusage_info_v4()
        _ = withUnsafeMutablePointer(to: &usage) {
            $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(getpid(), RUSAGE_INFO_V4, $0) }
        }
        while running < slots, let next = waiting.first {
            // Leave room for the canvas and caches. A large original can
            // always run alone, subject to the decoder's own size check.
            if running > 0 && max(reserved + Self.headroom, usage.ri_phys_footprint) + next.bytes > next.limit { break }
            take(next.id, Place(screen: false, cost: next.bytes))
            ready.append(waiting.removeFirst())
        }
        return ready
    }

    private mutating func count(_ place: Place, _ change: Int) {
        if place.screen { screens += change } else { running += change }
    }

    private mutating func take(_ id: UUID, _ place: Place) {
        places[id] = place
        count(place, 1)
        reserved += place.cost
    }

    /// A photo's place in the queue. Whoever gets one defers its release immediately, including on cancellation.
    package struct Turn: Sendable {
        fileprivate let id: UUID?
        @TaskLocal fileprivate static var current: UUID?

        package func callAsFunction() {
            guard let id else { return }
            update {
                guard let place = $0.places.removeValue(forKey: id) else { return }
                if place.stage != .left { $0.count(place, -1) }
                $0.reserved -= place.cost
            }
        }

        /// Draws the photo. If its task is cancelled while a drive still owes it the original, nobody waits for its place any more.
        package func hold<T>(isolation: isolated (any Actor)? = #isolation, _ draw: () async throws -> T) async rethrows -> T {
            try await withTaskCancellationHandler(operation: {
                try await Self.$current.withValue(id) { try await draw() }
            }, onCancel: { leave() }, isolation: isolation)
        }

        // Only a read can take for ever. All other work soon notices the cancellation and needs its memory until then.
        private func leave() {
            guard let id else { return }
            update {
                guard var place = $0.places[id], place.stage == .reading else { return }
                $0.count(place, -1)
                let kept = min(place.cost, UInt64(Imaging.originalLimit))
                $0.reserved -= place.cost - kept
                (place.cost, place.stage) = (kept, .left)
                $0.places[id] = place
            }
        }
    }

    // A small picture can be in a large file. Its buffer is allocated after fstat, before the first read.
    static func readingFile(bytes: UInt64) {
        guard let id = Turn.current else { return }
        shared.withLock { queue in
            guard let place = queue.places[id], place.stage == .reading, bytes > place.cost else { return }
            queue.reserved += bytes - place.cost
            queue.places[id]?.cost = bytes
        }
    }

    /// Lets a check stop here, like a drive that no longer answers.
    package nonisolated(unsafe) static var asking: @Sendable (URL) -> Void = { _ in }

    /// Every read of an original that a drive can hold up. One cancelled meanwhile holds at most the file, and never goes on to decode it.
    package static func reading<T>(_ url: URL, _ read: () throws -> T) throws -> T {
        func stage(_ from: Stage, _ to: Stage) -> Bool {
            guard let id = Turn.current else { return false }
            return shared.withLock {
                guard $0.places[id]?.stage == from else { return false }
                $0.places[id]?.stage = to
                return true
            }
        }
        try Task.checkCancellation()
        let first = stage(.working, .reading)
        let result = Result { () throws -> T in
            try Task.checkCancellation()
            asking(url)
            return try read()
        }
        if first { _ = stage(.reading, .working) }
        try Task.checkCancellation()
        return try result.get()
    }

    static func start(_ work: Work, bytes: UInt64, memory: UInt64) async -> Turn {
        let limit = limit(memory), cost = min(bytes, limit), id = UUID()
        if work == .screen {
            shared.withLock {
                $0.take(id, Place(screen: true, cost: cost))
            }
        } else {
            let admitted = await withTaskCancellationHandler {
                await withCheckedContinuation { turn in
                    let queued = update { queue in
                        guard !Task.isCancelled else { return false }
                        let index = queue.waiting.firstIndex { $0.work.rawValue > work.rawValue } ?? queue.waiting.endIndex
                        queue.waiting.insert(Request(id: id, work: work, bytes: cost, limit: limit, turn: turn), at: index)
                        return true
                    }
                    if !queued { turn.resume(returning: false) }
                }
            } onCancel: {
                let cancelled = update { queue -> Request? in
                    guard let i = queue.waiting.firstIndex(where: { $0.id == id }) else { return nil }
                    return queue.waiting.remove(at: i)
                }
                cancelled?.turn.resume(returning: false)
            }
            if !admitted { return Turn(id: nil) }
        }
        return Turn(id: id)
    }
}

extension Imaging {
    @concurrent package nonisolated func startPhoto(_ photo: Photo, _ work: PhotoBudget.Work,
                                        bytesPerPixel: Int = 32) async -> PhotoBudget.Turn {
        // Pending photos have no dimensions. RAW Add reads the embedded
        // picture, but a small PNG or JPEG can expand to a full frame.
        var pixels = Double(photo.width) * Double(photo.height)
        if photo.needsDetails, !photo.isRaw, !Task.isCancelled,
           let source = CGImageSourceCreateWithURL(photo.url as CFURL, nil),
           let header = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
           let width = header[kCGImagePropertyPixelWidth] as? Int,
           let height = header[kCGImagePropertyPixelHeight] as? Int {
            pixels = Double(width) * Double(height)
        }
        let bytes = max(64e6, pixels * Double(bytesPerPixel)) + Double(photo.pendingStamp?.size ?? 0)
        let cost = UInt64(min(12e9, max(0, bytes)))
        return await PhotoBudget.start(work, bytes: cost, memory: memory)
    }

    package func withPhoto<T>(_ photo: Photo, _ work: PhotoBudget.Work, bytesPerPixel: Int = 32,
                                          isolation: isolated (any Actor)? = #isolation,
                                          _ draw: () async throws -> T) async rethrows -> T {
        let release = await startPhoto(photo, work, bytesPerPixel: bytesPerPixel)
        defer { release() }
        return try await release.hold(isolation: isolation, draw)
    }
}
