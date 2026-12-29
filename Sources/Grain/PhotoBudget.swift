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

    private struct Place {
        let screen: Bool
        var cost: UInt64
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
                $0.count(place, -1)
                $0.reserved -= place.cost
            }
        }

        package func hold<T>(isolation: isolated (any Actor)? = #isolation, _ draw: () async throws -> T) async rethrows -> T {
            try await Self.$current.withValue(id) { try await draw() }
        }
    }

    // A small picture can be in a large file. Its buffer is allocated after fstat, before the first read.
    static func readingFile(bytes: UInt64) {
        guard let id = Turn.current else { return }
        shared.withLock { queue in
            guard let place = queue.places[id], bytes > place.cost else { return }
            queue.reserved += bytes - place.cost
            queue.places[id]?.cost = bytes
        }
    }

    // Only uninterruptible file work crosses this boundary. The caller keeps its
    // actor, caches and defers. A late answer can never touch any of them.
    private static let readers = OSAllocatedUnfairLock(initialState: [String: [UUID: Bool]]())

    // Passing a function itself as inout to withLock can wrap it in another
    // calling convention conversion on every read. Copy an immutable value.
    private struct Probe: Sendable { let ask: @Sendable (URL) -> Void }
    private static let probe = OSAllocatedUnfairLock(initialState: Probe(ask: { _ in }))
    package static var asking: @Sendable (URL) -> Void {
        get { probe.withLock { $0 }.ask }
        set { probe.withLock { $0 = Probe(ask: newValue) } }
    }

    package static func outstanding(_ url: URL) -> Int {
        readers.withLock { $0[Photo.drive(url)]?.count ?? 0 }
    }

    // A large file can take longer than a second. Count silence since the last chunk.
    @TaskLocal private static var activity: OSAllocatedUnfairLock<Int?>?

    static var onReader: Bool { activity != nil }

    static func progress() throws {
        try activity?.withLock {
            guard $0 != nil else { throw CancellationError() }
            $0 = 0
        }
    }

    package static func reading<T: Sendable>(_ url: URL, _ read: @escaping @Sendable () throws -> T) throws -> T {
        try Task.checkCancellation()
        if activity != nil { try progress(); return try read() }
        let drive = Photo.drive(url), id = UUID()
        // A busy drive can still answer. Refuse only when *all* its readers
        // have been left behind, never just because ten photos arrived at once.
        while try !readers.withLock({ drives in
            if let busy = drives[drive], busy.count == 10 {
                if busy.values.allSatisfy({ $0 }) { throw Failure("The original is unavailable.") }
                return false
            }
            drives[drive, default: [:]][id] = false
            return true
        }) {
            try Task.checkCancellation()
            usleep(1000)
        }
        let result = OSAllocatedUnfairLock<Result<T, Error>?>(initialState: nil)
        let clock = OSAllocatedUnfairLock<Int?>(initialState: 0)
        let done = DispatchSemaphore(value: 0)
        let place = Turn.current, ask = asking
        DispatchQueue.global(qos: .userInitiated).async {
            let answer = Result {
                try $activity.withValue(clock) {
                    try Turn.$current.withValue(place) {
                        ask(url)
                        try progress()
                        return try autoreleasepool(invoking: read)
                    }
                }
            }
            readers.withLock {
                $0[drive]?[id] = nil
                if $0[drive]?.isEmpty == true { $0[drive] = nil }
            }
            result.withLock { $0 = answer }
            done.signal()
        }
        // The synchronous ImageIO and file APIs also serve synchronous callers.
        // Never wait on the drive itself, or keep a lock across the wait.
        while done.wait(timeout: .now() + .milliseconds(10)) == .timedOut {
            let cancelled = Task.isCancelled
            let left = clock.withLock { ticks in
                ticks? += 1
                guard cancelled || ticks == 100 else { return false }
                ticks = nil
                return true
            }
            if left {
                readers.withLock { if $0[drive]?[id] != nil { $0[drive]?[id] = true } }
                try Task.checkCancellation()
                throw Failure("The original is unavailable.")
            }
        }
        try Task.checkCancellation()
        return try result.withLock { try $0!.get() }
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
           let size = try? PhotoBudget.reading(photo.url, { () -> Double? in
               guard let source = CGImageSourceCreateWithURL(photo.url as CFURL, nil),
                     let header = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
                     let width = header[kCGImagePropertyPixelWidth] as? Int,
                     let height = header[kCGImagePropertyPixelHeight] as? Int else { return nil }
               return Double(width) * Double(height)
           }) { pixels = size }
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
