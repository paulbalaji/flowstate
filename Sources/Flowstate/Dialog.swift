import SwiftUI
import Grain

struct Dialog: View {
    @Environment(\.workspaceAppearance) private var appearance
    let lib: Library
    let sheet: Sheet
    @ViewState private var name = ""
    /// The collection to rename. The place on show can change behind the dialogue.
    @ViewState private var collection = ""
    @ViewState private var credit = CreditEdit()
    @ViewState private var suggestions = [String]()

    private enum ClockMode: String, CaseIterable {
        case offset = "Offset", reference = "Set reference", events = "Shared events", reset = "Reset"
    }

    @ViewState private var mode = ClockMode.offset
    @ViewState private var offset = "60"
    @ViewState private var target = ""
    @ViewState private var events = SharedEvents()

    private struct TimePlan {
        let correction: TimeCorrection
        let targets: Set<Photo.ID>
        let before, after: String
        let suggestion: ClockSuggestion?
    }

    private var timePlan: TimePlan? {
        guard sheet == .time else { return nil }
        let selection = lib.sheetSelection
        let correction: TimeCorrection
        var review: ClockSuggestion?
        switch mode {
        case .offset:
            guard let minutes = Int(offset),
                  (-5256000...5256000).contains(minutes) else { return nil }
            correction = .shift(seconds: minutes * 60)
        case .reference:
            guard let shift = TimeCorrection.align(from: lib.sheetSource?.displayCapture ?? "", to: target) else { return nil }
            correction = shift
        case .events:
            guard let suggestion = events.suggestion(in: selection) else { return nil }
            correction = .shift(seconds: suggestion.seconds)
            review = suggestion
        case .reset: correction = .reset
        }
        let targets = review?.targets(in: selection) ?? selection.filter { correction.preview($0) != nil }
        guard let first = targets.first, let after = correction.preview(first) else { return nil }
        return TimePlan(correction: correction, targets: Set(targets.map(\.id)), before: first.displayCapture,
                        after: after, suggestion: review)
    }

    var title: String {
        switch sheet {
        case .ingest, .classicImport, .perspective, .panorama, .double, .statistics, .findOriginals, .copySettings, .syncSettings, .savePreset, .renamePreset, .export: ""
        case .smart: "New Smart Collection from Filters"
        case .snapshot: lib.editingSnapshot == nil ? "New Snapshot" : "Rename Snapshot"
        case .removePhoto: lib.sheetSource?.virtualCopy == nil ? "Remove Photo from Project" : "Remove Virtual Copy"
        case .album: "New Collection from Selection"
        case .credit: "Credit and Keywords"
        case .time: "Adjust Capture Time"
        case .rename: "Rename Collection"
        }
    }

    var body: some View {
        let plan = timePlan
        return GeometryReader { area in
            let space = CGSize(width: max(1, area.size.width - 24), height: max(1, area.size.height - 28))
            let compact = sheet == .smart || sheet == .album || sheet == .rename || sheet == .credit
            let normal = min(compact ? 420 : 580, max(390, space.width * 0.47))
            let width = min(space.width, sheet == .time && mode == .events ? 580 : normal)
            VStack(alignment: .leading, spacing: 16) {
                Text(title).font(.system(size: Style.title, weight: .medium))
                // The name field’s focus ring extends past the scroll view on three sides.
                StudioForm { fields }.scrollClipDisabled(sheet == .smart)
                if sheet == .time { timeSummary(plan) }
                actions(plan)
            }
            .padding(Style.margin)
            .frame(width: width)
            .font(.system(size: 12)).buttonStyle(StudioButtonStyle())
            .toggleStyle(StudioToggleStyle())
            .dialogueSurface()
            .position(x: area.size.width / 2, y: area.size.height / 2)
        }
    }

    private func actions(_ plan: TimePlan?) -> some View {
        HStack {
            if sheet == .snapshot || sheet == .removePhoto {
                if let source = lib.sheetSource {
                    Text(source.name + (source.virtualCopy == nil ? "" : " · Virtual copy"))
                        .lineLimit(1).truncationMode(.middle).foregroundStyle(appearance.caption)
                }
            } else if sheet == .album || sheet == .credit {
                Text(PhotoCount(lib.sheetSelection).label).font(.figures(Style.body)).foregroundStyle(appearance.caption)
            }
            Spacer()
            Button("Cancel") { lib.sheet = nil }.keyboardShortcut(.cancelAction)
            Button(sheet == .removePhoto ? "Remove" : "Save") {
                submit(plan)
            }.buttonStyle(StudioButtonStyle(primary: true)).keyboardShortcut(.defaultAction).disabled(lib.project.saves.paused || !valid(plan))
        }
    }

    /// Photos without a time are left out, so say how many of the selection that leaves.
    private func affected(_ plan: TimePlan?) -> String {
        let count = lib.count(plan?.targets ?? []), all = PhotoCount(lib.sheetSelection)
        return count == all ? count.label : "\(count.files.formatted()) of " + PhotoCount.fileLabel(all.files)
    }

    private func timeSummary(_ plan: TimePlan?) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            if let suggestion = plan?.suggestion {
                let seconds = abs(suggestion.seconds)
                let shift = String(format: "%@%02d:%02d:%02d", suggestion.seconds < 0 ? "−" : "+",
                                   seconds / 3600, seconds / 60 % 60, seconds % 60)
                Text("\(shift)  ·  \(suggestion.support) supporting events  ·  \(suggestion.residual) s max. drift")
                    .font(.figures(Style.body)).foregroundStyle(Color.ink)
                Text("Adjust \(lib.count(plan?.targets ?? []).label) from \(suggestion.targetSerial) only.")
                    .lineLimit(1).truncationMode(.middle)
            } else if mode == .events {
                Text("Match at least two distinct events. Only the camera under Adjust will change.")
                    .foregroundStyle(appearance.caption)
            } else {
                Text(affected(plan) + " will change. The original files stay as they are.").foregroundStyle(appearance.caption)
            }
            if let plan {
                Text(CaptureLabel.text(plan.before) + " → " + CaptureLabel.text(plan.after)).font(.figures(Style.body)).foregroundStyle(Color.active)
            }
        }
    }

    private var fields: some View {
        VStack(alignment: .leading, spacing: Style.groupGap) {
            switch sheet {
            case .ingest, .classicImport, .perspective, .panorama, .double, .statistics, .findOriginals, .copySettings, .syncSettings, .savePreset, .renamePreset, .export: EmptyView()
            case .snapshot:
                StudioField("Snapshot name", text: $name, request: lib.sheetField).onAppear { name = lib.snapshotName }
            case .removePhoto:
                if lib.sheetSource?.virtualCopy != nil {
                    Text("This removes only this copy, its snapshots and its export history.")
                } else {
                    let copies = max(0, lib.sheetSelection.count - 1)
                    let detail = copies == 0 ? "" : copies == 1 ? "its virtual copy, " : "its \(copies) virtual copies, "
                    Text("This removes the photo, \(detail)snapshots and export history from the project but keeps the original file on disk.")
                }
            case .album, .rename:
                StudioField("Collection name", text: $name, request: lib.sheetField)
                    .onAppear { if sheet == .rename { collection = lib.scope.title; name = collection } }
            case .smart:
                StudioField("Collection name", text: $name, request: lib.sheetField)
                Text(smartNameTaken ? "This name is already in use." : "Keeps the current search and filters, and always looks through all photos.")
                    .captionInk(smartNameTaken ? .ink : nil)
            case .time:
                HStack {
                    Text("Change")
                    StudioPicker("Change", selection: $mode, options: ClockMode.allCases) { $0.rawValue }
                }
                if mode == .offset {
                    HStack {
                        Text("Minutes")
                        StudioField("Minutes", text: $offset).frame(width: 90).help("A minus sign moves the time back")
                    }
                }
                if mode == .reference {
                    Text("Set the active photo’s time. The same shift applies to all selected photos.")
                    StudioField("yyyy:MM:dd HH:mm:ss", text: $target).accessibilityLabel("Reference date and time").onAppear { target = lib.sheetSource?.displayCapture ?? "" }
                }
                if mode == .events {
                    SharedEventFields(selection: lib.sheetSelection, engine: lib.viewer, originalRevision: lib.originalRevision, events: $events)
                }
            case .credit:
                CreditFields(edit: $credit, suggestions: suggestions)
                    .onAppear {
                        credit = CreditEdit(lib.sheetSelection)
                        suggestions = Array(Set(lib.photos.flatMap(\.keywords))).sorted()
                    }
            }
        }
    }

    private var smartNameTaken: Bool {
        let value = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return lib.savedFilters.contains { $0.name.localizedCaseInsensitiveCompare(value) == .orderedSame }
    }

    private func valid(_ plan: TimePlan?) -> Bool {
        switch sheet {
        case .ingest, .classicImport, .perspective, .panorama, .double, .statistics, .findOriginals, .copySettings, .syncSettings, .savePreset, .renamePreset, .export: false
        case .time: plan != nil
        case .smart: !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !smartNameTaken
        case .rename: !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !lib.albums.contains(name.trimmingCharacters(in: .whitespacesAndNewlines))
        case .album: !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        case .credit, .snapshot, .removePhoto: true
        }
    }

    private func submit(_ plan: TimePlan?) {
        guard !lib.project.saves.paused, lib.error == nil else { return }
        let value = name.trimmingCharacters(in: .whitespacesAndNewlines)
        switch sheet {
        case .ingest, .classicImport, .perspective, .panorama, .double, .statistics, .findOriginals, .copySettings, .syncSettings, .savePreset, .renamePreset, .export: break
        case .smart: lib.saveFilter(named: value)
        case .snapshot: return lib.saveSnapshot(value)
        case .removePhoto: return lib.confirmRemoval()
        case .album: lib.change(lib.sheetTargets) { $0.albums.insert(value) }
        case .time:
            if let plan { lib.change(plan.targets) { plan.correction.apply(to: &$0) } }
        case .rename: lib.replaceCollection(collection, with: value)
        case .credit: lib.change(lib.sheetTargets, credit.apply)
        }
        if lib.error == nil { lib.sheet = nil }
    }
}
