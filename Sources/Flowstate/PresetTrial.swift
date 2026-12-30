import Grain
import GrainZig
import SwiftUI

/// The selection as it was when Try opened, and what the preset in view would make of it.
/// Nothing here is saved. Apply takes the edits and checks each photo in the project again.
@MainActor @Observable final class PresetTrial {
    let items: [Photo]
    let total: PhotoCount
    /// Photos in closed stacks, which only their top photo stands for.
    let hidden: PhotoCount
    let index: [Photo.ID: Int]
    private let viewer: Imaging
    private let staggerRAWs: Bool
    private let issues: [URL: OriginalIssue]
    /// The originals as they were when Try opened, for every preset.
    private let stamps: Task<[FileStamp?], Never>
    private(set) var pinned: Preset?
    private(set) var temporary: Preset?
    /// Stays on screen until the next preset’s edits are ready, so the grid never flashes back.
    private(set) var plan: [Change] = []
    private(set) var summary = sg_preset_summary()
    private(set) var positions = [Int]()
    private(set) var includedCount = PhotoCount.zero
    private(set) var skippedCount = PhotoCount.zero
    private(set) var partialCount = PhotoCount.zero
    private(set) var excluded = Set<Photo.ID>()
    /// These could not be drawn. They stay out of every preset until Try is opened again.
    private(set) var failures = [Photo.ID: String]()
    private var changed = Set<Photo.ID>()
    let driveWait = DriveWait()
    var message: String?
    private var planned: UUID?
    @ObservationIgnored private var plans = [UUID: [Change]]()
    @ObservationIgnored private var work: Task<Void, Never>?
    @ObservationIgnored private var pictures = [(id: Photo.ID, edits: Edits, preview: Imaging.Preview)]()
    // 24 reduced RAWs take about 200 MB, enough for the rows in view.
    private static let kept = 24
    @ObservationIgnored private var originals = [Imaging.TrialOriginal]()
    @ObservationIgnored var visibility = [Photo.ID: Int]()
    @ObservationIgnored var current: Photo.ID?
    @ObservationIgnored var hovered: Photo.ID?
    @ObservationIgnored private var waiting = [(id: Photo.ID, turn: CheckedContinuation<Void, Never>)]()
    @ObservationIgnored private var active = Set<Photo.ID>()
    @ObservationIgnored private var closed = false
    @ObservationIgnored var gridPosition: Double?

    enum Skip: Sendable {
        case offline, unreadable, unread, unchanged

        var title: String {
            switch self {
            case .offline: "Offline"
            case .unreadable: "Can’t be read"
            case .unread: "Original not read yet"
            case .unchanged: "No change"
            }
        }
    }

    struct Change: Sendable {
        let edits: Edits
        var stamp: FileStamp?
        var skip: Skip?
        var missing = [String]()
        var omitted = [String]()
    }

    init(_ items: [Photo], hidden: PhotoCount, viewer: Imaging, issues: [URL: OriginalIssue], preset: Preset?) {
        self.items = items
        total = PhotoCount(items)
        self.hidden = hidden
        index = Dictionary(uniqueKeysWithValues: items.indices.map { (items[$0].id, $0) })
        self.viewer = viewer
        staggerRAWs = viewer.memory >= 24 << 30 && items.allSatisfy(Imaging.canReduce)
        self.issues = issues
        stamps = Self.stamps(of: items, wait: driveWait)
        choose(preset)
    }

    /// Apply waits for the originals. Said only if a drive takes its time.
    var checking = false {
        didSet {
            slow?.cancel()
            if message == Self.asking { message = nil }
            guard checking else { return }
            slow = Task { [weak self] in
                do { try await Task.sleep(for: .milliseconds(500)) } catch { return }
                self?.message = Self.asking
            }
        }
    }
    @ObservationIgnored private var slow: Task<Void, Never>?
    private static let asking = "Checking the originals. Press Esc to leave without applying."

    @ObservationIgnored private var applying: Task<[FileStamp?], Never>?

    func currentStamps(at positions: [Int]) async -> [FileStamp?] {
        let request = Self.stamps(of: positions.map { items[$0] }, wait: driveWait)
        applying = request
        defer { applying = nil }
        return await request.value
    }

    private static func stamps(of items: [Photo], wait: DriveWait) -> Task<[FileStamp?], Never> {
        Task {
            await PhotoBudget.$waitingForDrive.withValue(wait.update) {
                var result = [FileStamp?]()
                for photo in items where !Task.isCancelled { result.append(try? await photo.askStamp()) }
                return result
            }
        }
    }

    var showing: Preset? { temporary ?? pinned }

    func close() {
        closed = true
        stamps.cancel()
        applying?.cancel()
        work?.cancel()
        originals = []
    }

    func choose(_ preset: Preset?, temporary preview: Bool = false) {
        let previous = showing?.reading
        if !preview { pinned = preset }
        temporary = preview ? preset : nil
        plans = plans.filter { $0.key == pinned?.reading || $0.key == temporary?.reading }
        guard showing?.reading != previous else { review(); return }
        work?.cancel()
        message = nil
        guard let showing else { show([], of: nil); return }
        if let ready = plans[showing.reading] { show(ready, of: showing.reading); return }
        review()
        work = Task { [weak self, items, viewer, issues, stamps] in
            do {
                let result = try await Self.prepare(showing, items: items, stamps: stamps.value, viewer: viewer, issues: issues)
                try Task.checkCancellation()
                self?.plans[showing.reading] = result
                self?.show(result, of: showing.reading)
            } catch {
                if !Task.isCancelled { self?.message = error.localizedDescription }
            }
        }
    }

    private func show(_ next: [Change], of preset: UUID?) {
        plan = next
        planned = preset
        review()
    }

    @concurrent nonisolated private static func prepare(_ preset: Preset, items: [Photo], stamps: [FileStamp?], viewer: Imaging,
                                                        issues: [URL: OriginalIssue]) async throws -> [Change] {
        try zip(items, stamps).map { original, stamp in
            try Task.checkCancellation()
            let issue = issues[original.url]
            guard issue != .offline, let stamp else { return Change(edits: original.edits, skip: .offline) }
            guard issue == nil, !original.needsDetails, viewer.canEdit(original, issue: nil) else {
                return Change(edits: original.edits, skip: .unreadable)
            }
            // A crop fits only a photo that is known the right way up.
            guard !preset.needsOrientation(of: original) else { return Change(edits: original.edits, skip: .unread) }
            let result = preset.applying(to: original)
            return Change(edits: result.edits, stamp: stamp, skip: result.edits == original.edits ? .unchanged : nil,
                          missing: preset.missing(on: original, omitted: result.omitted), omitted: result.omitted)
        }
    }

    func toggle(_ id: Photo.ID) {
        guard let i = index[id], excluded.contains(id) || reason(i) == nil else { return }
        excluded.formSymmetricDifference([id])
        review()
    }

    /// Why this photo keeps its own edits, apart from being left out.
    func reason(_ i: Int) -> String? {
        if changed.contains(items[i].id) { return "Changed since" }
        if !plan.isEmpty, let skip = plan[i].skip { return skip.title }
        return failures[items[i].id] == nil ? nil : "Can’t be shown"
    }

    /// Its original can't be opened, so nothing here can change how it looks.
    func keepsEdits(_ photo: Photo) async -> Bool {
        guard let i = index[photo.id], items[i].edits == photo.edits else { return false }
        if issues[photo.url] != nil { return true }
        return (try? await EngineQueue.stamp(photo)) == nil
    }

    func failed(_ id: Photo.ID, _ reason: String) {
        guard failures[id] == nil else { return }
        failures[id] = reason
        review()
    }

    /// These no longer match the project. They stay out until Try is opened again.
    func outdated(_ ids: Set<Photo.ID>) {
        changed.formUnion(ids)
        let count = PhotoCount(items.filter { ids.contains($0.id) })
        message = count.short + (count.photos == 1 ? " has changed since you opened Try and is left out." : " have changed since you opened Try and are left out.")
            + " Check the others and apply again."
        review()
    }

    func count(_ skip: Skip...) -> PhotoCount {
        PhotoCount(plan.indices.compactMap { i in
            plan[i].skip.map(skip.contains) == true && !excluded.contains(items[i].id) ? items[i] : nil
        })
    }

    /// What every included photo misses. The bar says it once, so the tiles don’t.
    private(set) var missingEverywhere = [String]()

    private(set) var transformNotice: String?

    /// “3 without White Balance”, or how many miss something when that differs.
    var partial: String? {
        if let transformNotice { return transformNotice }
        guard summary.partial > 0 else { return nil }
        let missing = Set(positions.map { plan[$0].missing }.filter { !$0.isEmpty })
        if !missingEverywhere.isEmpty { return "Without \(missingEverywhere.joined(separator: ", "))" }
        return missing.count == 1 ? "\(partialCount.photos) without \(missing.first!.joined(separator: ", "))" : "\(partialCount.photos) in part"
    }

    /// Draws a picture that no saved preview can give.
    func render(_ photo: Photo) async throws -> Imaging.Preview {
        guard Imaging.canReduce(photo) else {
            return try await opening(photo.id) { try await self.viewer.trialRender(photo) }
        }
        return try await viewer.trialRender(photo, from: original(photo))
    }

    /// Opens a RAW in view while the next preset is being chosen, which then only has to draw it.
    func prepare(_ photo: Photo) async throws {
        guard Imaging.canReduce(photo), reason(index[photo.id] ?? 0) == nil else { return }
        _ = try await original(photo)
    }

    private func original(_ photo: Photo) async throws -> Imaging.TrialOriginal {
        func ready() -> Imaging.TrialOriginal? {
            guard let i = originals.lastIndex(where: { $0.suits(photo) }) else { return nil }
            originals.append(originals.remove(at: i))
            return originals.last
        }
        if let found = ready() { return found }
        return try await opening(photo.id) {
            if let found = ready() { return found }
            let next = try await self.viewer.openTrial(photo)
            // Kept even if this preset is no longer wanted. The next one needs the same original.
            if self.originals.count == Self.kept { self.originals.removeFirst() }
            if !self.closed { self.originals.append(next) }
            return next
        }
    }

    // Give the first RAW the whole queue, then overlap the remaining reads.
    private var openingLimit: Int {
        guard staggerRAWs else { return 2 }
        return originals.isEmpty ? 1 : 3
    }

    // Reconsider the visible rows whenever an opening finishes. A change of
    // preset can queue the same photo again while its original is still opening.
    private func admit() {
        func priority(_ id: Photo.ID) -> (Int, Int, Int) {
            (visibility[id] ?? 2, id == hovered ? 0 : id == current ? 1 : 2, index[id] ?? 0)
        }
        while active.count < openingLimit, let next = waiting.indices.filter({ !active.contains(waiting[$0].id) })
            .min(by: { priority(waiting[$0].id) < priority(waiting[$1].id) }) {
            let request = waiting.remove(at: next)
            active.insert(request.id)
            request.turn.resume()
        }
    }

    func opening<T: Sendable>(_ id: Photo.ID, _ work: () async throws -> T) async throws -> T {
        try Task.checkCancellation()
        await withCheckedContinuation { turn in
            waiting.append((id, turn))
            if active.count < openingLimit { Task { admit() } }
        }
        defer {
            active.remove(id)
            admit()
        }
        try Task.checkCancellation()
        return try await PhotoBudget.$waitingForDrive.withValue(driveWait.update) { try await work() }
    }

    // Going back to a preset, such as after a glance at another, needs no second drawing.
    func picture(_ photo: Photo) -> Imaging.Preview? { pictures.last { $0.id == photo.id && $0.edits == photo.edits }?.preview }

    func remember(_ preview: Imaging.Preview, of photo: Photo) {
        if pictures.count == 48 { pictures.removeFirst() }
        pictures.append((photo.id, photo.edits, preview))
    }

    private func review() {
        transformNotice = nil
        guard !plan.isEmpty else {
            positions = []
            missingEverywhere = []
            summary = sg_preset_summary()
            summary.excluded = excluded.count
            return
        }
        let candidates = plan.indices.map { i in
            sg_preset_candidate(excluded: excluded.contains(items[i].id), unavailable: failures[items[i].id] != nil || changed.contains(items[i].id),
                                changed: plan[i].skip == nil, partial: !plan[i].missing.isEmpty)
        }
        var indices = [Int](repeating: 0, count: candidates.count)
        summary = sg_preset_review(candidates, candidates.count, temporary == nil && pinned != nil && planned == pinned?.reading, &indices)
        positions = Array(indices.prefix(summary.included))
        includedCount = PhotoCount(positions.map { items[$0] })
        skippedCount = PhotoCount(candidates.indices.compactMap { i in
            let item = candidates[i]
            return !item.excluded && (item.unavailable || !item.changed) ? items[i] : nil
        })
        partialCount = PhotoCount(positions.compactMap { plan[$0].missing.isEmpty ? nil : items[$0] })
        // An omitted setting can be the only change. Count those photos
        // even though Apply has nothing to write for them.
        if let showing, planned == showing.reading {
            let always = showing.unsupported.filter { $0.hasPrefix("Perspective") }
            transformNotice = Preset.transformNotice(plan.indices.compactMap { i in
                guard !candidates[i].excluded, !candidates[i].unavailable,
                      plan[i].skip == nil || plan[i].skip == .unchanged else { return nil }
                return (items[i].name, always + plan[i].omitted)
            })
        }
        let first = positions.first.map { plan[$0].missing } ?? []
        missingEverywhere = positions.allSatisfy { plan[$0].missing == first } ? first : []
    }
}

struct PresetTrialBar: View {
    let lib: Library
    let session: PresetTrial

    var body: some View {
        let counts = session.summary
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Text(session.showing?.name ?? "Current").fontWeight(.medium).truncationMode(.middle)
                Text(session.total.label).captionInk()
                if session.hidden.files > 0 {
                    Text("\(session.hidden.photos) hidden in stacks").captionInk().layoutPriority(-1)
                        .help("Only the top photo of a closed stack gets the preset. To include the others, cancel and open the stack.")
                }
                if counts.excluded > 0 { Text("\(lib.count(session.excluded).photos) left out").captionInk() }
                if counts.skipped > 0 {
                    Text("\(session.skippedCount.photos) skipped").foregroundStyle(Color.warning).help("These photos stay as they are. Each one says why.")
                }
                if let partial = session.partial {
                    let hint = session.missingEverywhere.isEmpty ? "Each photo says what it leaves out." : "These photos cannot take this part of the preset."
                    Text(partial).foregroundStyle(Color.warning).help(session.transformNotice ?? hint)
                }
                Spacer(minLength: 0)
                Button("Cancel", action: lib.cancelPresentation).help("Cancel (Esc)")
                Button(counts.included == 0 ? "Apply" : "Apply to \(session.includedCount.photos)", action: lib.applyTrial)
                    .buttonStyle(StudioButtonStyle(primary: true))
                    .disabled(!counts.can_apply).help("Apply to the included photos (⌘Return)")
            }
            .padding(10)
            if let message = session.driveWait.message ?? session.message {
                Text(message).foregroundStyle(Color.warning).frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 10).padding(.bottom, 10)
            }
        }
        .buttonStyle(StudioButtonStyle()).font(.system(size: Style.body))
        .foregroundStyle(Color.ink).lineLimit(1).modifier(PanelSurface(kind: .bar))
    }
}
