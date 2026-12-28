import Foundation
import os

// All projects, including their independent export and preview actors, share
// this queue. Reserve once per original, never for a cached slider draw.
package struct PhotoBudget {
    package enum Work: Int { case screen, grid, batch, preview }

    static func limit(_ memory: UInt64) -> UInt64 {
        switch memory >> 30 {
        case 36...: 12_000_000_000
        case 24...: 8_000_000_000
        case 16...: 5_000_000_000
        default: 2_500_000_000
        }
    }

    private struct Request {
        let work: Work
        let bytes, limit: UInt64
        let turn: CheckedContinuation<Void, Never>
    }
    private static let shared = OSAllocatedUnfairLock(initialState: PhotoBudget())
    private var waiting = [Request]()
    private var running = 0
    private var reserved: UInt64 = 0
    private var pressure = false

    package static func memoryPressure(_ low: Bool) {
        shared.withLock {
            $0.pressure = low
            $0.admit()
        }
    }

    private mutating func admit() {
        guard !waiting.isEmpty else { return }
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
            if running > 0 && max(reserved + 400_000_000, usage.ri_phys_footprint) + next.bytes > next.limit { break }
            running += 1
            reserved += next.bytes
            waiting.removeFirst().turn.resume()
        }
    }

    // The caller defers release immediately, including on cancellation.
    static func start(_ work: Work, bytes: UInt64, memory: UInt64) async -> @Sendable () -> Void {
        let limit = limit(memory), cost = min(bytes, limit)
        await withCheckedContinuation { turn in
            shared.withLock { queue in
                let index = queue.waiting.firstIndex { $0.work.rawValue > work.rawValue } ?? queue.waiting.endIndex
                queue.waiting.insert(Request(work: work, bytes: cost, limit: limit, turn: turn), at: index)
                queue.admit()
            }
        }
        return {
            shared.withLock {
                $0.running -= 1
                $0.reserved -= cost
                $0.admit()
            }
        }
    }
}

extension Imaging {
    package nonisolated func startPhoto(_ photo: Photo, _ work: PhotoBudget.Work,
                                        bytesPerPixel: Int = 32) async -> @Sendable () -> Void {
        let bytes = Double(photo.width) * Double(photo.height) * Double(bytesPerPixel)
        let cost = UInt64(min(12e9, max(64e6, bytes)))
        return await PhotoBudget.start(work, bytes: cost, memory: memory)
    }
}
