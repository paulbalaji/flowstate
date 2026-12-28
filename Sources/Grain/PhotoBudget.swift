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
                lock.withLock { $0.admit() }
            }
        }
        return lock
    }()
    private var waiting = [Request]()
    private var running = 0
    private var reserved: UInt64 = 0
    private var pressure = false
    private var screens = 0

    static var drawingScreen: Bool { shared.withLock { $0.screens != 0 } }

    // A pan can keep part or all of its linear frame after the draw ends.
    static func detail(from previous: UInt64, to current: UInt64) {
        guard previous != current else { return }
        shared.withLock {
            $0.reserved = $0.reserved - previous + current
            $0.admit()
        }
    }

    package static func memoryPressure(_ low: Bool) {
        shared.withLock {
            $0.pressure = low
            $0.admit()
        }
    }

    private mutating func admit() {
        guard screens == 0, !waiting.isEmpty else { return }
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
            running += 1
            reserved += next.bytes
            waiting.removeFirst().turn.resume(returning: true)
        }
    }

    // The caller defers release immediately, including on cancellation.
    static func start(_ work: Work, bytes: UInt64, memory: UInt64) async -> @Sendable () -> Void {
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
                    shared.withLock { queue in
                        guard !Task.isCancelled else { return turn.resume(returning: false) }
                        let index = queue.waiting.firstIndex { $0.work.rawValue > work.rawValue } ?? queue.waiting.endIndex
                        queue.waiting.insert(Request(id: id, work: work, bytes: cost, limit: limit, turn: turn), at: index)
                        queue.admit()
                    }
                }
            } onCancel: {
                shared.withLock { queue in
                    guard let i = queue.waiting.firstIndex(where: { $0.id == id }) else { return }
                    queue.waiting.remove(at: i).turn.resume(returning: false)
                    queue.admit()
                }
            }
            if !admitted { return {} }
        }
        return {
            shared.withLock {
                if work == .screen { $0.screens -= 1 } else { $0.running -= 1 }
                $0.reserved -= cost
                $0.admit()
            }
        }
    }
}

extension Imaging {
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
        return await PhotoBudget.start(work, bytes: cost, memory: memory)
    }
}
