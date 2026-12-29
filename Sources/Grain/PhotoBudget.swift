import Foundation
import ImageIO
import os

// All projects, including their independent export and preview actors, share
// this queue. The canvas can always start ahead of a batch.
package struct PhotoBudget {
    package enum Work {
        case screen, grid, importing, export, preview

        var priority: Int {
            switch self {
            case .screen: 0
            case .grid: 1
            case .importing, .export: 2
            case .preview: 3
            }
        }
    }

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
        let reference: Bool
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
    private var running = [Work: Int]()
    private var reserved: UInt64 = 0
    private var pressure = false
    private var screens = 0

    // The gap between draws holds no pixels. Only the last draw can
    // extend the pause, and returning to Grid ends it for that viewer.
    private var pause: (viewer: ObjectIdentifier, until: DispatchTime)?

    private var nextStart: DispatchTime?

    private mutating func waitForNextStart() {
        // Leave room within the second for timer coalescing and the next gap between draws.
        let deadline = DispatchTime.now() + .milliseconds(950)
        nextStart = deadline
        DispatchQueue.global().asyncAfter(deadline: deadline) { Self.update { _ in } }
    }

    fileprivate static func drew(_ viewer: ObjectIdentifier) {
        let until = DispatchTime.now() + .milliseconds(200)
        shared.withLock { $0.pause = (viewer, until) }
        DispatchQueue.global().asyncAfter(deadline: until) {
            update { if $0.pause?.until == until { $0.pause = nil } }
        }
    }

    static func returnToGrid(_ viewer: Imaging) {
        update { if $0.pause?.viewer == ObjectIdentifier(viewer) { $0.pause = nil } }
    }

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

    // Every Grid source needs a place, including a saved proxy that
    // turns out to need the original for a mask or a refinement.
    private func nextRequest(onlyReferences: Bool) -> Int? {
        if pause != nil {
            // Let an idle kind of work make progress without adding another
            // worker to a batch that's already competing with the canvas.
            return waiting.firstIndex {
                (!onlyReferences || $0.reference) && running[$0.work, default: 0] == 0
            }
        }
        let gridFull = running[.grid, default: 0] >= EngineQueue.limit
        let eligible = waiting.indices.lazy.filter { !gridFull || self.waiting[$0].work != .grid }
        return eligible.min { waiting[$0].work.priority < waiting[$1].work.priority }
    }

    private mutating func admit() -> [Request] {
        // Between draws give the oldest eligible job a turn each second.
        // Never interrupt a job or bypass the memory and worker limits.
        if pause == nil { nextStart = nil }
        guard screens == 0, !waiting.isEmpty else { return [] }
        if pause != nil, nextStart == nil { waitForNextStart() }
        // A pending original can serve both Add and the visible tile. Let one
        // read run between frames without taking the next turn from Grid.
        let onlyReferences = nextStart.map { $0 > .now() } ?? false
        if onlyReferences, !waiting.contains(where: { $0.reference }) { return [] }
        var ready = [Request]()
        let mac = ProcessInfo.processInfo
        let serial = pressure || mac.isLowPowerModeEnabled || mac.thermalState.rawValue >= ProcessInfo.ThermalState.serious.rawValue
        let slots = serial ? 1 : max(1, mac.activeProcessorCount / 2)
        var usage = rusage_info_v4()
        _ = withUnsafeMutablePointer(to: &usage) {
            $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(getpid(), RUSAGE_INFO_V4, $0) }
        }
        var count = running.values.reduce(0, +)
        while count < slots, let index = nextRequest(onlyReferences: onlyReferences) {
            let next = waiting[index]
            // Leave room for the canvas and caches. A large original can
            // always run alone, subject to the decoder's own size check.
            if count > 0 && max(reserved + Self.headroom, usage.ri_phys_footprint) + next.bytes > next.limit { break }
            running[next.work, default: 0] += 1
            count += 1
            reserved += next.bytes
            ready.append(waiting.remove(at: index))
            if pause != nil {
                if !onlyReferences { waitForNextStart() }
                break
            }
        }
        return ready
    }

    // The caller defers release immediately, including on cancellation.
    static func start(_ work: Work, bytes: UInt64, memory: UInt64, reference: Bool = false) async -> @Sendable () -> Void {
        let limit = limit(memory), cost = min(bytes, limit)
        if work == .screen {
            shared.withLock {
                $0.screens += 1
                $0.reserved += cost
            }
        } else {
            let id = UUID()
            let admitted = await withTaskCancellationHandler {
                await withCheckedContinuation { turn in
                    let queued = update { queue in
                        guard !Task.isCancelled else { return false }
                        queue.waiting.append(Request(id: id, work: work, reference: reference, bytes: cost, limit: limit, turn: turn))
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
            if !admitted { return {} }
        }
        return {
            update {
                if work == .screen { $0.screens -= 1 } else { $0.running[work, default: 0] -= 1 }
                $0.reserved -= cost
            }
        }
    }
}

extension Imaging {
    // Keep the screen's place between slider frames, including Show Spots.
    // All background work must pass admit, even a late Grid refinement.
    @concurrent package nonisolated func startCanvas(_ photo: Photo) async -> @Sendable () -> Void {
        let release = await startPhoto(photo, .screen)
        return { [viewer = ObjectIdentifier(self)] in
            PhotoBudget.drew(viewer)
            release()
        }
    }

    @concurrent package nonisolated func startPhoto(_ photo: Photo, _ work: PhotoBudget.Work,
                                        bytesPerPixel: Int = 32) async -> @Sendable () -> Void {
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
        return await PhotoBudget.start(work, bytes: cost, memory: memory, reference: work == .importing && photo.needsDetails)
    }
}
