import Foundation
import GrainZig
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
        let ticket: UUID
        let work: Work
        let bytes, memory: UInt64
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

    // A single RAW must fit even when the queue grants it the whole budget.
    // Allow three RGBA16 planes plus headroom. The queue still reserves
    // additional scratch space when scheduling simultaneous jobs.
    private static let sensorBytes: UInt64 = 3 * 8

    static func sensorSites(_ bytes: Data) -> Int {
        bytes.withUnsafeBytes { sg_raw_sites($0.bindMemory(to: UInt8.self).baseAddress, $0.count) }
    }

    static func checkRaw(_ bytes: Data, memory: UInt64) throws {
        let current = Turn.current.flatMap { id in shared.withLock { $0.places[id]?.memory } }
        try checkSensor(sensorSites(bytes), memory: current ?? memory)
    }

    // Import and Develop must agree even when two Macs share a queue
    // budget but have different amounts of physical memory.
    static func maximumPixels(_ memory: UInt64) -> Int {
        let planes = Int((limit(memory) - headroom) / sensorBytes)
        let working = Int(Double(memory) * 0.75 / Imaging.bytesPerPixel)
        return min(planes, working, sg_raw_maximum_sites())
    }

    static func checkSensor(_ sites: Int, memory: UInt64) throws {
        guard sites >= 0, sites <= maximumPixels(memory) else {
            throw Failure("This RAW is too large to edit on this Mac. Open a smaller TIFF or use a Mac with more memory.")
        }
    }

    private var waiting = [Request]()
    private var running = [Work: Int]()
    private var reserved: UInt64 = 0
    private var pressure = false
    private var screens = Set<UUID>()
    private var places = [UUID: Place]()

    private struct Place {
        let work: Work
        let memory: UInt64
        var cost: UInt64
        enum Buffer { case none, requested, reserved }
        var buffer = Buffer.none
        var paused = false
        var charge: UInt64 { paused && buffer != .reserved ? 0 : cost }
    }

    // For checks.
    package static var counts: (screens: Int, running: Int, waiting: Int, reserved: UInt64) {
        shared.withLock { ($0.screens.count, $0.running.values.reduce(0, +), $0.waiting.count, $0.reserved) }
    }

    // The gap between draws holds no pixels. Only the last draw can
    // extend the pause, and returning to Grid ends it for that viewer.
    private var pause: (viewer: ObjectIdentifier, until: DispatchTime)?

    private var nextStart: DispatchTime?

    // A held slider or brush can go quiet between draws. Its last picture and its release are edits.
    // Copied RAWs wait for those alone, because each one that’s read redraws the window. A second
    // reader waits for every picture.
    private var editing = Set<ObjectIdentifier>()
    private var lastEdit = DispatchTime(uptimeNanoseconds: 1), lastDraw = DispatchTime(uptimeNanoseconds: 1)

    package static func drag(_ viewer: Imaging, held: Bool) {
        shared.withLock {
            let id = ObjectIdentifier(viewer)
            if held { $0.editing.insert(id) }
            else if $0.editing.remove(id) != nil { $0.lastEdit = .now() }
        }
    }

    /// Nobody has edited for that long.
    private func quiet(for pause: DispatchTimeInterval) -> Bool { editing.isEmpty && lastEdit + pause <= .now() }

    /// Give way to somebody who edits, until `pause` after the last change. After `limit` it’s this work’s turn anyway,
    /// also if the end of a drag got lost.
    package static func giveWay(for pause: DispatchTimeInterval, atMost limit: DispatchTimeInterval) async {
        let latest = DispatchTime.now() + limit
        while shared.withLock({ !$0.quiet(for: pause) }), .now() < latest, !Task.isCancelled { try? await Task.sleep(for: .milliseconds(20)) }
    }

    /// A new row redraws the window. While a slider is held, and until the picture after it is there,
    /// only one gets through each second.
    package static func rowDuringEdit() async { await giveWay(for: .milliseconds(200), atMost: .seconds(1)) }

    /// Reading a copied RAW, which nobody waits for. Even one start a second can be felt in a drag.
    package static func afterEdits() async { await giveWay(for: .seconds(1), atMost: .seconds(10)) }

    /// Nobody edits or waits for a photo.
    package static var unedited: Bool { shared.withLock { $0.screens.isEmpty && $0.quiet(for: .seconds(1)) } }

    /// Nothing has been drawn for a second either.
    package static var idle: Bool { unedited && shared.withLock { $0.lastDraw + .seconds(1) <= .now() } }

    @TaskLocal static var spare = false

    static func checkReader() throws {
        try Task.checkCancellation()
        if spare && !idle { throw CancellationError() }
    }

    private mutating func waitForNextStart() {
        // Leave room within the second for timer coalescing and the next gap between draws.
        let deadline = DispatchTime.now() + .milliseconds(950)
        nextStart = deadline
        DispatchQueue.global().asyncAfter(deadline: deadline) { Self.update { _ in } }
    }

    static func drew(_ viewer: ObjectIdentifier, interactive: Bool) {
        // A passive redraw (including Navigator and the histogram on return
        // from Export) needs its turn, but no gap for another pointer sample.
        let until = interactive ? DispatchTime.now() + .milliseconds(200) : nil
        shared.withLock {
            $0.lastDraw = .now()
            if let until { ($0.pause, $0.lastEdit) = ((viewer, until), $0.lastDraw) }
        }
        guard let until else { return }
        DispatchQueue.global().asyncAfter(deadline: until) {
            update { if $0.pause?.until == until { $0.pause = nil } }
        }
    }

    static func returnToGrid(_ viewer: Imaging) {
        update { if $0.pause?.viewer == ObjectIdentifier(viewer) { $0.pause = nil } }
    }

    // Pan frames and cached mask limits can outlive the draw that made them.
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
    private func nextRequest() -> Int? {
        if pause != nil {
            // Let an idle kind of work make progress without adding another
            // worker to a batch that's already competing with the canvas.
            return waiting.firstIndex { running[$0.work, default: 0] == 0 }
        }
        let gridFull = running[.grid, default: 0] >= EngineQueue.limit
        let eligible = waiting.indices.lazy.filter { !gridFull || self.waiting[$0].work != .grid }
        return eligible.min { waiting[$0].work.priority < waiting[$1].work.priority }
    }

    private mutating func admit() -> [Request] {
        // Between draws give the oldest eligible job a turn each second.
        // Never interrupt a job or bypass the memory and worker limits.
        if pause == nil { nextStart = nil }
        guard screens.isEmpty, !waiting.isEmpty else { return [] }
        if pause != nil {
            if nextStart == nil { waitForNextStart() }
            guard let nextStart, nextStart <= .now() else { return [] }
        }
        var ready = [Request]()
        let mac = ProcessInfo.processInfo
        let serial = pressure || mac.isLowPowerModeEnabled || mac.thermalState.rawValue >= ProcessInfo.ThermalState.serious.rawValue
        let slots = serial ? 1 : max(1, mac.activeProcessorCount / 2)
        var usage = rusage_info_v4()
        _ = withUnsafeMutablePointer(to: &usage) {
            $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(getpid(), RUSAGE_INFO_V4, $0) }
        }
        var count = running.values.reduce(0, +)
        while count < slots, let index = nextRequest() {
            let next = waiting[index]
            // A cache or silent drive can hold bytes indefinitely. Let
            // one photo run alone even when its reservation won't fit.
            let extra = places[next.id].map { $0.cost - $0.charge } ?? next.bytes
            if count > 0 && max(reserved + Self.headroom, usage.ri_phys_footprint) + extra > Self.limit(next.memory) { break }
            take(next.id, Place(work: next.work, memory: next.memory, cost: next.bytes))
            count += 1
            // Sibling reads can finish together. Reacquire their one
            // photo place once, even when pressure permits only one.
            waiting.removeAll { request in
                guard request.id == next.id else { return false }
                ready.append(request)
                return true
            }
            if pause != nil {
                waitForNextStart()
                break
            }
        }
        return ready
    }

    private mutating func take(_ id: UUID, _ place: Place) {
        if place.work == .screen {
            screens.insert(id)
        } else { running[place.work, default: 0] += 1 }
        reserved -= places[id]?.charge ?? 0
        var active = places[id] ?? place
        // A silent sibling can lend this place again immediately. Charge
        // the pending file here, before the reader leaves the queue.
        if active.buffer == .requested { active.buffer = .reserved }
        active.paused = false
        places[id] = active
        reserved += active.cost
    }

    /// A photo's place in the queue. Whoever gets one defers its release immediately, including on cancellation.
    package struct Turn: Sendable {
        fileprivate let id: UUID?
        @TaskLocal fileprivate static var current: UUID?

        package func callAsFunction() { pause(finishing: true) }

        fileprivate func pause(finishing: Bool = false) {
            guard let id else { return }
            update {
                guard var place = $0.places[id], finishing || !place.paused else { return }
                if place.work == .screen {
                    $0.screens.remove(id)
                } else if !place.paused {
                    $0.running[place.work, default: 0] -= 1
                }
                $0.reserved -= place.charge
                if finishing {
                    $0.places[id] = nil
                } else {
                    place.paused = true
                    $0.places[id] = place
                    $0.reserved += place.charge
                }
            }
        }

        package func hold<T>(isolation: isolated (any Actor)? = #isolation, _ draw: () async throws -> T) async rethrows -> T {
            try await Self.$current.withValue(id) { try await draw() }
        }
    }

    private struct NeedsReservation: Error {}

    // A small picture can be in a large file. Its buffer is allocated after fstat, before the first read.
    static func readingFile(bytes: UInt64) throws {
        guard let id = Turn.current else { return }
        try shared.withLock { queue in
            guard var place = queue.places[id] else { throw NeedsReservation() }
            let previous = place.charge
            place.cost = max(place.cost, bytes)
            if place.paused && place.buffer != .reserved {
                place.buffer = .requested
                queue.places[id] = place
                throw NeedsReservation()
            }
            place.buffer = .reserved
            queue.places[id] = place
            queue.reserved += place.cost - previous
        }
    }

    // Passing a function itself as inout to withLock can wrap it in another
    // calling convention conversion on every read. Copy an immutable value.
    private struct Probe: Sendable {
        var ask: @Sendable (URL) -> Void
        var chunk: (@Sendable (Int) -> Void)?
        var clockBytes: (@Sendable (Int) -> Void)?
    }
    private static let probe = OSAllocatedUnfairLock(initialState: Probe(ask: { _ in }))
    package static var asking: @Sendable (URL) -> Void {
        get { probe.withLock { $0 }.ask }
        set { probe.withLock { $0.ask = newValue } }
    }
    package static var transferred: (@Sendable (Int) -> Void)? {
        get { probe.withLock { $0 }.chunk }
        set { probe.withLock { $0.chunk = newValue } }
    }

    package static var clockBytes: (@Sendable (Int) -> Void)? {
        get { probe.withLock { $0 }.clockBytes }
        set { probe.withLock { $0.clockBytes = newValue } }
    }

    @TaskLocal package static var waitingForDrive: (@MainActor @Sendable (UUID, String?) -> Void)?
    @TaskLocal fileprivate static var activity: OSAllocatedUnfairLock<ContinuousClock.Instant?>?

    static func progress(_ bytes: Int = 0) throws {
        guard let activity else { return }
        if bytes > 0 { transferred?(bytes) }
        try activity.withLock {
            guard $0 != nil else { throw CancellationError() }
            $0 = .now
        }
    }

    package enum Read: Equatable {
        case stamp, bytes(Int), digest(FileStamp), thumbnail, header, date(FileStamp?)
        case separate(UUID)
    }

    package static func reading<T: Sendable>(_ url: URL, _ kind: Read = .separate(UUID()),
                                    _ read: @escaping @Sendable () throws -> T) async throws -> T {
        let turn = Turn(id: Turn.current)
        while true {
            let reply = await OriginalReads.shared.ask(url, kind, turn, read)
            try Task.checkCancellation()
            // Siblings share one place. A reply can reclaim it and a still
            // silent sibling can lend it again on the next silence check.
            if let id = turn.id, let paused = shared.withLock({ $0.places[id] }), paused.paused {
                _ = await start(paused.work, cost: paused.cost, memory: paused.memory, id: id)
                try Task.checkCancellation()
            }
            if case .failure(is NeedsReservation) = reply { continue }
            return try reply.get()
        }
    }

    package static func subscribers(_ url: URL) async -> Int { await OriginalReads.shared.subscribers(url) }

    package static func outstanding(_ url: URL) async -> Int { await OriginalReads.shared.count(url) }

    package static func renamed(_ volume: URL, to destination: URL) async {
        await OriginalReads.shared.renamed(volume, to: destination)
    }

    package static func unmounted(_ volume: URL) async { await OriginalReads.shared.unmounted(volume) }

    package static func simulateSilence(_ duration: Duration) async {
        await OriginalReads.shared.check(at: .now + duration)
    }

    static func start(_ work: Work, bytes: UInt64, memory: UInt64) async -> Turn {
        let limit = limit(memory)
        return await start(work, cost: min(bytes, limit), memory: memory)
    }

    private static func start(_ work: Work, cost: UInt64, memory: UInt64, id original: UUID? = nil) async -> Turn {
        let ticket = UUID()
        let id = original ?? ticket
        if work == .screen {
            shared.withLock {
                $0.take(id, Place(work: work, memory: memory, cost: cost))
            }
        } else {
            let admitted = await withTaskCancellationHandler {
                await withCheckedContinuation { turn in
                    let immediate = update { queue -> Bool? in
                        guard !Task.isCancelled else { return false }
                        if queue.places[id]?.paused == false { return true }
                        queue.waiting.append(Request(id: id, ticket: ticket, work: work, bytes: cost, memory: memory, turn: turn))
                        return nil
                    }
                    if let immediate { turn.resume(returning: immediate) }
                }
            } onCancel: {
                let cancelled = update { queue -> Request? in
                    guard let i = queue.waiting.firstIndex(where: { $0.ticket == ticket }) else { return nil }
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
    // Keep the screen's place between slider frames, including Show Spots.
    // All background work must pass admit, even a late Grid refinement.
    package func withCanvas<T>(_ photo: Photo, interactive: Bool = true, bytesPerPixel: Int = 32,
                               isolation: isolated (any Actor)? = #isolation, _ draw: () async throws -> T) async rethrows -> T {
        let release = await startPhoto(photo, .screen, bytesPerPixel: bytesPerPixel)
        defer { PhotoBudget.drew(ObjectIdentifier(self), interactive: interactive); release() }
        return try await release.hold(isolation: isolation, draw)
    }

    static func checksSensor(_ ext: String) -> Bool {
        usesSensorSize(ext) || ext == "raf" || ext == "dng"
    }

    nonisolated func checkImportSize(_ url: URL) async throws {
        guard Self.checksSensor(url.pathExtension.lowercased()) else { return }
        if let stamp = try await FileStamp.read(url), stamp.size > Self.originalLimit(url) {
            throw Failure("This RAW file is too large to open on this Mac.")
        }
        guard let pixels = await Self.headerPixels(url) else { return }
        try PhotoBudget.checkSensor(Int(exactly: pixels) ?? Int.max, memory: memory)
    }

    static func headerPixels(_ url: URL) async -> Double? {
        try? await PhotoBudget.reading(url, .header) { () -> Double? in
            if checksSensor(url.pathExtension.lowercased()) {
                let file = try FolderDiscovery.openLocal(url)
                defer { try? file.close() }
                // The full-size directory may follow a large embedded JPEG.
                // Stop as soon as we know the sensor size, before copying.
                var prefix = Data()
                let limit = originalLimit(url)
                while prefix.count < limit {
                    let chunk = min(max(65536, prefix.count), 8 << 20, limit - prefix.count)
                    guard let next = try file.read(upToCount: chunk), !next.isEmpty else { break }
                    prefix.append(next)
                    let sites = PhotoBudget.sensorSites(prefix)
                    if sites > 0 { return Double(sites) }
                    try PhotoBudget.progress(next.count)
                }
            }
            let header = Photo.properties(at: url)
            let ext = url.pathExtension.lowercased(), raw = Self.raw.contains(ext)
            if raw, !Self.needsDevelopedSize(ext, header) { return nil }
            // At least Copy's allowance if ImageIO only saw a thumbnail.
            let minimum = raw ? 64e6 : 0
            guard let width = header?[kCGImagePropertyPixelWidth] as? Int,
                  let height = header?[kCGImagePropertyPixelHeight] as? Int else { return minimum }
            return max(minimum, Double(width) * Double(height))
        }
    }

    @concurrent package nonisolated func startPhoto(_ photo: Photo, _ work: PhotoBudget.Work,
                                        bytesPerPixel: Int = 32) async -> PhotoBudget.Turn {
        // Reserve a full decode if the embedded preview can give the wrong dimensions.
        var pixels = Double(photo.width) * Double(photo.height)
        if photo.needsDetails, !Task.isCancelled, !photo.isRaw || photo.format == "ARW" || Self.checksSensor(photo.format.lowercased()),
           let size = await Self.headerPixels(photo.url) { pixels = size }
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

// Only system calls occupy a thread. The actor owns the queue and subscribers,
// never the bytes being filled. Requests for different facts about the same
// file follow one another. Identical requests share the same immutable reply.
private actor OriginalReads {
    static let shared = OriginalReads()
    private typealias Reply = Result<any Sendable, Error>

    private struct Listener {
        let turn: PhotoBudget.Turn
        let notice: (@MainActor @Sendable (UUID, String?) -> Void)?
        let finish: (Reply) -> Void
        var notified = false
    }

    private final class Request {
        let url: URL
        let kind: PhotoBudget.Read
        let read: @Sendable () throws -> any Sendable
        let token = UUID()
        let activity = OSAllocatedUnfairLock<ContinuousClock.Instant?>(initialState: .now)
        // Keep the queue key and read closure unchanged. A rename follows
        // only requests already on that volume, never a reuse of its name.
        var resolved = OSAllocatedUnfairLock<URL?>(initialState: nil)
        var renamedVolume: URL?
        var listeners = [UUID: Listener]()
        var running = false

        init(_ url: URL, _ kind: PhotoBudget.Read, _ read: @escaping @Sendable () throws -> any Sendable) {
            self.url = url
            self.kind = kind
            self.read = read
        }

        func belongs(to volume: URL) -> Bool {
            let root = volume.pathComponents
            if let renamedVolume { return renamedVolume.pathComponents.starts(with: root) }
            return url.pathComponents.starts(with: root) || resolved.withLock { $0?.pathComponents.starts(with: root) == true }
        }

        func finish(_ id: UUID, _ result: Reply) {
            guard let listener = listeners.removeValue(forKey: id) else { return }
            if listener.notified, let notice = listener.notice { DispatchQueue.main.async { notice(id, nil) } }
            listener.finish(result)
        }
    }

    private var drives = [String: [Request]]()
    private var timer: Task<Void, Never>?

    func subscribers(_ url: URL) -> Int { drives[Photo.drive(url)]?.first { $0.url == url }?.listeners.count ?? 0 }

    func count(_ url: URL) -> Int { drives[Photo.drive(url)]?.filter(\.running).count ?? 0 }

    func ask<T: Sendable>(_ url: URL, _ kind: PhotoBudget.Read, _ turn: PhotoBudget.Turn,
                          _ read: @escaping @Sendable () throws -> T) async -> Result<T, Error> {
        let drive = Photo.drive(url), id = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                guard !Task.isCancelled else { return continuation.resume(returning: .failure(CancellationError())) }
                let request: Request
                if let shared = drives[drive]?.first(where: { $0.url == url && $0.kind == kind && $0.renamedVolume == nil && !$0.listeners.isEmpty }) {
                    request = shared
                } else {
                    request = Request(url, kind, read)
                    // A different fact queued behind this path sees the same link.
                    if let first = drives[drive]?.first(where: { $0.url == url && $0.renamedVolume == nil }) {
                        request.resolved = first.resolved
                    }
                    drives[drive, default: []].append(request)
                }
                request.listeners[id] = Listener(turn: turn, notice: PhotoBudget.waitingForDrive) { reply in
                    let typed = reply.flatMap { value -> Result<T, Error> in
                        guard let result = value as? T else { return .failure(Failure("Could not read the original.")) }
                        return .success(result)
                    }
                    continuation.resume(returning: typed)
                }
                // A busy drive can start the read as soon as another finishes.
                // Keep its memory reserved until the silence check says otherwise.
                admit(drive)
            }
        } onCancel: {
            Task { await self.cancel(drive, id) }
        }
    }

    private func cancel(_ drive: String, _ id: UUID) {
        guard let request = drives[drive]?.first(where: { $0.listeners[id] != nil }) else { return }
        request.finish(id, .failure(CancellationError()))
        if request.listeners.isEmpty {
            request.activity.withLock { $0 = nil }
            if !request.running { remove(request, drive) }
        }
    }

    func renamed(_ volume: URL, to destination: URL) {
        for pending in drives.values {
            for request in pending where request.belongs(to: volume) { request.renamedVolume = destination }
        }
    }

    func unmounted(_ volume: URL) {
        // Links and former names can put the same volume in different queues.
        // Keep siblings of a nested mount, even in the same queue.
        for drive in drives.keys {
            drives[drive]?.removeAll { request in
                guard request.belongs(to: volume) else { return false }
                request.activity.withLock { $0 = nil }
                for id in request.listeners.keys { request.finish(id, .failure(POSIXError(.ENODEV))) }
                return true
            }
            if drives[drive]?.isEmpty == true { drives[drive] = nil }
            else { admit(drive) }
        }
    }

    private func admit(_ drive: String) {
        guard let pending = drives[drive] else { return }
        if timer == nil {
            timer = Task {
                while !drives.isEmpty {
                    try? await Task.sleep(for: .milliseconds(200))
                    check(at: .now)
                }
                timer = nil
            }
        }
        var busy = Set(pending.filter(\.running).map(\.url))
        for request in pending where !request.running {
            if busy.count == 10 { break }
            guard busy.insert(request.url).inserted else { continue }
            request.running = true
            request.activity.withLock { $0 = .now }
            let read = request.read, activity = request.activity, url = request.url, token = request.token
            let place = request.listeners.values.first?.turn.id, resolved = request.resolved
            DispatchQueue.global(qos: .userInitiated).async {
                let reply = Result {
                    try PhotoBudget.$activity.withValue(activity) {
                        try PhotoBudget.Turn.$current.withValue(place) {
                            // Resolve links on the reader thread, never on the shared actor.
                            let target = url.resolvingSymlinksInPath()
                            resolved.withLock { $0 = target }
                            PhotoBudget.asking(url)
                            try PhotoBudget.progress()
                            return try autoreleasepool(invoking: read)
                        }
                    }
                }
                Task { await self.done(drive, token, reply) }
            }
        }
    }

    private func done(_ drive: String, _ token: UUID, _ result: Reply) {
        guard let request = drives[drive]?.first(where: { $0.token == token }) else { return }
        for id in request.listeners.keys { request.finish(id, result) }
        remove(request, drive)
    }

    private func remove(_ request: Request, _ drive: String) {
        drives[drive]?.removeAll { $0 === request }
        if drives[drive]?.isEmpty == true { drives[drive] = nil }
        else { admit(drive) }
    }

    func check(at now: ContinuousClock.Instant) {
        for (drive, requests) in drives {
            // A queue behind healthy reads is not a sleeping drive.
            let moving = requests.contains { request in
                request.running && request.activity.withLock { last in last.map { now - $0 < .seconds(1) } ?? false }
            }
            for request in requests where request.running || !moving {
                guard let last = request.activity.withLock({ $0 }), now - last >= .seconds(1) else { continue }
                for (id, listener) in request.listeners {
                    listener.turn.pause()
                    if now - last >= .seconds(3), !listener.notified, let notice = listener.notice {
                        request.listeners[id]?.notified = true
                        DispatchQueue.main.async { notice(id, drive) }
                    }
                }
            }
        }
    }
}
