import Grain
import GrainZig
import SwiftUI

/// Keep edits by position in the selection as it was when Try opened.
/// Only the live records at Apply supply ratings, snapshots and other metadata.
@MainActor @Observable final class PresetTrial {
    let items: [Photo]
    let index: [Photo.ID: Int]
    private let viewer: Imaging
    private let issues: [URL: OriginalIssue]
    private(set) var pinned: Preset?
    private(set) var temporary: Preset?
    private(set) var plan: [Change] = []
    private(set) var summary = sg_preset_summary()
    private(set) var positions = [Int]()
    private(set) var excluded = Set<Photo.ID>()
    private(set) var failures = [Photo.ID: String]()
    var message: String?
    @ObservationIgnored private var work: Task<Void, Never>?
    @ObservationIgnored var gridPosition: Double?

    struct Change: Sendable {
        let edits: Edits
        let stamp: FileStamp?
        let reason: String?
        let skipped: [String]
    }

    init(_ items: [Photo], viewer: Imaging, issues: [URL: OriginalIssue], preset: Preset?) {
        self.items = items
        index = Dictionary(uniqueKeysWithValues: items.indices.map { (items[$0].id, $0) })
        self.viewer = viewer
        self.issues = issues
        choose(preset)
    }

    var showing: Preset? { temporary ?? pinned }

    func cancel() {
        work?.cancel()
        work = nil
    }

    func choose(_ preset: Preset?, temporary preview: Bool = false) {
        let previous = showing?.id
        if !preview { pinned = preset }
        temporary = preview ? preset : nil
        guard showing?.id != previous else { review(); return }
        cancel()
        message = nil
        plan = []
        failures = [:]
        review()
        guard let showing else { return }
        work = Task { [weak self, items, viewer, issues] in
            do {
                let result = try await Self.prepare(showing, items: items, viewer: viewer, issues: issues)
                try Task.checkCancellation()
                self?.plan = result
                self?.review()
            } catch {
                if !Task.isCancelled { self?.message = error.localizedDescription }
            }
        }
    }

    @concurrent nonisolated private static func prepare(_ preset: Preset, items: [Photo], viewer: Imaging,
                                                        issues: [URL: OriginalIssue]) async throws -> [Change] {
        let saved = try preset.saved.map {
            try $0.edits.applying(to: items, fromRaw: $0.raw, groups: $0.groups, previous: nil).edits
        }
        return try items.indices.map { i in
            try Task.checkCancellation()
            var photo = items[i]
            let issue = issues[photo.url]
            let stamp = photo.localStamp
            guard issue == nil, stamp != nil, !photo.needsDetails, viewer.canEdit(photo, issue: issue) else {
                let reason = issue?.badgeTitle ?? (stamp == nil ? "Offline" : "Locked")
                return Change(edits: photo.edits, stamp: nil, reason: reason, skipped: [])
            }
            var skipped = preset.effect(on: photo).skipped
            if let saved {
                photo.edits = saved[i]
                if let source = preset.saved, source.groups.contains(.masks),
                   source.edits.masks != photo.edits.masks { skipped.append("Masking") }
            } else {
                preset.apply(to: &photo)
            }
            let reason = photo.edits == items[i].edits ? "Unchanged" : nil
            return Change(edits: photo.edits, stamp: stamp, reason: reason, skipped: skipped)
        }
    }

    func toggle(_ id: Photo.ID) {
        guard let i = index[id], excluded.contains(id) || (failures[id] == nil && (plan.isEmpty || plan[i].reason == nil)) else { return }
        excluded.formSymmetricDifference([id])
        review()
    }

    func failed(_ reasons: [Photo.ID: String]) {
        failures.merge(reasons) { original, _ in original }
        review()
    }

    private func review() {
        guard !plan.isEmpty else {
            positions = []
            summary = sg_preset_summary()
            summary.excluded = excluded.count
            return
        }
        let candidates = plan.indices.map { i in
            let id = items[i].id
            return sg_preset_candidate(excluded: excluded.contains(id), unavailable: failures[id] != nil,
                                       changed: plan[i].reason == nil, partial: !plan[i].skipped.isEmpty)
        }
        var indices = [Int](repeating: 0, count: candidates.count)
        summary = sg_preset_review(candidates, candidates.count, temporary == nil && pinned != nil, &indices)
        positions = Array(indices.prefix(summary.included))
    }
}

struct PresetTrialBar: View {
    let lib: Library
    let session: PresetTrial

    var body: some View {
        let counts = session.summary
        HStack(spacing: 12) {
            Text(session.showing?.name ?? "Current").fontWeight(.medium).truncationMode(.middle)
            Text(photoCountLabel(session.items.count))
            if counts.excluded > 0 { Text("\(counts.excluded) left out") }
            if counts.skipped > 0 { Text("\(counts.skipped) skipped") }
            if counts.partial > 0 { Text("\(counts.partial) partial").foregroundStyle(Color.warning) }
            Spacer(minLength: 0)
            Button("Cancel", action: lib.cancelPresentation).help("Cancel (Esc)")
            Button(counts.included == 0 ? "Apply" : "Apply \(counts.included)", action: lib.applyTrial)
                .buttonStyle(StudioButtonStyle(primary: true))
                .disabled(!counts.can_apply).help("Apply to the included photos (⌘Return)")
        }
        .buttonStyle(StudioButtonStyle()).font(.system(size: Style.body))
        .foregroundStyle(Color.ink).lineLimit(1).padding(10).background(Color.panel)
        if let message = session.message {
            Text(message).foregroundStyle(Color.warning).padding(6)
        }
    }
}
