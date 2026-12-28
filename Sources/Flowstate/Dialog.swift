import SwiftUI
import Grain

struct Dialog: View {
    let lib: Library
    let sheet: Sheet
    @ViewState private var name = ""
    /// The collection to rename. The place on show can change behind the dialogue.
    @ViewState private var collection = ""
    @ViewState private var destination: URL?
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
        case .ingest, .classicImport, .perspective, .statistics, .findOriginals, .copySettings, .syncSettings, .savePreset, .renamePreset, .export: ""
        case .smart: "New smart collection"
        case .snapshot: lib.editingSnapshot == nil ? "New snapshot" : "Rename snapshot"
        case .removePhoto: lib.sheetSource?.virtualCopy == nil ? "Remove photo from catalogue?" : "Remove virtual copy?"
        case .album: "New collection"
        case .credit: "Credit and keywords"
        case .time: "Adjust capture time"
        case .rename: "Rename collection"
        }
    }

    var body: some View {
        let plan = timePlan
        return GeometryReader { area in
            let space = CGSize(width: max(1, area.size.width - 24), height: max(1, area.size.height - 28))
            let compact = sheet == .smart || sheet == .album || sheet == .rename || sheet == .credit
            let normal = min(compact ? 420 : 580, max(390, space.width * 0.47))
            let width = min(space.width, sheet == .time && mode == .events ? 580 : normal)
            HStack(spacing: 1) {
                if sheet == .export {
                    ImportBrowser(folder: Binding(get: { destination ?? .picturesDirectory },
                                                  set: { destination = $0 }), title: "Destination")
                        .frame(width: 225)
                        .task {
                            guard lib.exportNotice == nil, let previous = lib.previousExport,
                                  let folder = await previous.availableFolder(),
                                  !Task.isCancelled, destination == nil else { return }
                            destination = folder
                        }
                    ExportPanel(lib: lib, destination: destination)
                        .frame(width: min(580, max(1, space.width - 226)))
                } else {
                    VStack(alignment: .leading, spacing: 16) {
                        Text(title).font(.system(size: Style.title, weight: .medium))
                        StudioForm { fields }
                        if sheet == .time { timeSummary(plan) }
                        actions(plan)
                    }
                    .padding(Style.margin)
                    .frame(width: width)
                }
            }
            .font(.system(size: 12)).buttonStyle(StudioButtonStyle())
            .toggleStyle(StudioToggleStyle())
            .frame(height: sheet == .export ? min(630, space.height) : nil)
            .dialogueSurface()
            .position(x: area.size.width / 2, y: area.size.height / 2)
        }
    }

    private func actions(_ plan: TimePlan?) -> some View {
        HStack {
            if sheet == .snapshot || sheet == .removePhoto {
                if let source = lib.sheetSource {
                    Text(source.name + (source.virtualCopy == nil ? "" : " · Virtual copy"))
                        .lineLimit(1).truncationMode(.middle).foregroundStyle(Color.quietInk)
                }
            } else if sheet == .album || sheet == .credit {
                Text(photoCountLabel(lib.sheetSelection.count)).font(.figures(Style.body)).foregroundStyle(Color.quietInk)
            }
            Spacer()
            Button("Cancel") { lib.sheet = nil }.keyboardShortcut(.cancelAction)
            Button(sheet == .removePhoto ? "Remove" : "Save") {
                submit(plan)
            }.buttonStyle(StudioButtonStyle(primary: true)).keyboardShortcut(.defaultAction).disabled(!valid(plan))
        }
    }

    /// Photos without a time are left out, so say how many of the selection that leaves.
    private func affected(_ plan: TimePlan?) -> String {
        let count = plan?.targets.count ?? 0, all = lib.sheetSelection.count
        return count == all ? photoCountLabel(count) : "\(count) of \(photoCountLabel(all))"
    }

    private func timeSummary(_ plan: TimePlan?) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            if let suggestion = plan?.suggestion {
                let seconds = abs(suggestion.seconds)
                let shift = String(format: "%@%02d:%02d:%02d", suggestion.seconds < 0 ? "−" : "+",
                                   seconds / 3600, seconds / 60 % 60, seconds % 60)
                Text("\(shift)  ·  \(suggestion.support) supporting events  ·  \(suggestion.residual) s max. drift")
                    .font(.figures(Style.body)).foregroundStyle(Color.ink)
                Text("Adjust \(photoCountLabel(plan?.targets.count ?? 0)) from \(suggestion.targetSerial) only.")
                    .lineLimit(1).truncationMode(.middle)
            } else if mode == .events {
                Text("Match at least two distinct events. Only the camera under Adjust will change.")
                    .foregroundStyle(Color.quietInk)
            } else {
                Text(affected(plan) + " will change. The original files stay as they are.").foregroundStyle(Color.quietInk)
            }
            if let plan {
                Text(CaptureLabel.text(plan.before) + " → " + CaptureLabel.text(plan.after)).font(.figures(Style.body)).foregroundStyle(Color.active)
            }
        }
    }

    private var fields: some View {
        VStack(alignment: .leading, spacing: Style.groupGap) {
            switch sheet {
            case .ingest, .classicImport, .perspective, .statistics, .findOriginals, .copySettings, .syncSettings, .savePreset, .renamePreset, .export: EmptyView()
            case .snapshot:
                StudioField("Snapshot name", text: $name).onAppear { name = lib.snapshotName }
            case .removePhoto:
                if lib.sheetSource?.virtualCopy != nil {
                    Text("This removes only this copy, its snapshots and its export history.")
                } else {
                    let copies = max(0, lib.sheetSelection.count - 1)
                    let detail = copies == 0 ? "" : copies == 1 ? "its virtual copy, " : "its \(copies) virtual copies, "
                    Text("This removes the photo, \(detail)snapshots and export history from the catalogue but keeps the original file on disk.")
                }
            case .album, .rename:
                StudioField("Collection name", text: $name)
                    .onAppear { if sheet == .rename { collection = lib.scope.title; name = collection } }
            case .smart:
                StudioField("Collection name", text: $name)
                Text(smartNameTaken ? "This name is already in use." : "Keeps the current search and filters, and always looks through all photos.")
                    .foregroundStyle(smartNameTaken ? Color.ink : .quietInk)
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
        case .ingest, .classicImport, .perspective, .statistics, .findOriginals, .copySettings, .syncSettings, .savePreset, .renamePreset, .export: false
        case .time: plan != nil
        case .smart: !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !smartNameTaken
        case .rename: !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !lib.albums.contains(name.trimmingCharacters(in: .whitespacesAndNewlines))
        case .album: !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        case .credit, .snapshot, .removePhoto: true
        }
    }

    private func submit(_ plan: TimePlan?) {
        defer { lib.sheet = nil }
        let value = name.trimmingCharacters(in: .whitespacesAndNewlines)
        switch sheet {
        case .ingest, .classicImport, .perspective, .statistics, .findOriginals, .copySettings, .syncSettings, .savePreset, .renamePreset, .export: break
        case .smart: lib.saveFilter(named: value)
        case .snapshot: lib.saveSnapshot(value)
        case .removePhoto: lib.confirmRemoval()
        case .album: lib.change(lib.sheetTargets) { $0.albums.insert(value) }
        case .time:
            if let plan { lib.change(plan.targets) { plan.correction.apply(to: &$0) } }
        case .rename: lib.replaceCollection(collection, with: value)
        case .credit: lib.change(lib.sheetTargets, credit.apply)
        }
    }
}

private struct ExportPanel: View {
    let lib: Library
    let destination: URL?
    @ViewState private var options = ExportOptions()
    @ViewState private var start = "1"
    @ViewState private var limitSize = false
    @ViewState private var kilobytes = "1000"
    @ViewState private var edgePreset: Int? = 0
    @ViewState private var customEdge = "2048"
    @ViewState private var collapsed = Set<String>()
    @AppStorage("openExportsInJPEGmini") private var rememberJPEGmini = false
    @ViewState private var jpegminiAvailable = false
    @ViewState private var checking: Task<Void, Never>?
    @ViewState private var managingPresets = false
    @ViewState private var sample: Result<ExportOptions.Example, Error>?
    @ViewState private var includeCredit = false

    private var defaults: ExportOptions {
        var settings = ExportOptions()
        settings.includeCredit = includeCredit
        settings.jpegmini = rememberJPEGmini
        return settings
    }

    private var renaming: Bool { !options.prefix.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    private var includesJPEG: Bool { options.format.includesJPEG }
    private var resizes: Bool { includesJPEG || options.format == .tiff }
    private var sendJPEGs: Bool { includesJPEG && jpegminiAvailable && options.jpegmini }

    private var preview: (text: String, options: ExportOptions?) {
        var export = options
        export.maxJPEGBytes = nil
        if renaming {
            guard let number = Int(start) else { return ("Enter a valid starting number.", nil) }
            export.startNumber = number
        }
        if includesJPEG {
            if limitSize {
                guard let kb = Int(kilobytes), let bytes = ExportOptions.byteLimit(kilobytes: kb) else {
                    return ("Enter a positive whole number of KB.", nil)
                }
                export.maxJPEGBytes = bytes
            }
        }
        if resizes {
            if let edgePreset {
                export.longEdge = edgePreset
            } else {
                guard let edge = Int(customEdge), (1...100_000).contains(edge) else {
                    return ("Enter a long edge from 1 to 100,000 px.", nil)
                }
                export.longEdge = edge
            }
        }
        do {
            guard let example = try sample?.get(), example.format == export.format else { return ("Preparing filenames…", nil) }
            let names = try example.filenames(export)
            guard let first = names.first else { return ("Nothing to export in this format", nil) }
            let label = example.count == 1 ? first : "\(example.count) files  ·  " + names.joined(separator: ", ")
            return (label, export)
        } catch {
            return (error.localizedDescription, nil)
        }
    }

    var body: some View {
        let plan = preview
        let reason = lib.job != nil ? "Wait for the photos that are being copied or exported." : managingPresets ? "Finish editing the preset." :
            (destination == nil ? lib.exportNotice ?? "Choose a folder." : plan.options == nil ? plan.text : nil)
        VStack(alignment: .leading, spacing: Style.groupGap) {
            HStack(spacing: Style.margin) {
                Text("Export").font(.system(size: Style.title, weight: .medium))
                ExportPresets(settings: plan.options, defaults: defaults, managing: $managingPresets, apply: apply).disabled(checking != nil)
            }
            ScrollView {
                VStack(spacing: Style.groupGap) {
                    section("Export location") {
                        row("Folder") {
                            Text(destination?.path ?? "None selected")
                                .font(.fileName(Style.body)).lineLimit(1).truncationMode(.head).help(destination?.path ?? "Choose a folder")
                        }
                        row("Existing files") {
                            StudioPicker("Existing files", selection: $options.conflict,
                                         options: options.writesLightroomEdits ? [.skip, .number] : ExportConflict.allCases) { $0 == .number ? "Number" : $0.rawValue }
                        }
                    }
                    section("File naming") {
                        row("Prefix") {
                            StudioField("Leave blank to keep original names", text: $options.prefix)
                                .accessibilityLabel("Filename prefix")
                        }
                        if renaming {
                            row("Start number") {
                                StudioField("1", text: $start).frame(width: 90)
                                    .font(.figures(Style.body)).accessibilityLabel("Start number")
                                Toggle("Pad to four digits", isOn: $options.padSequence)
                            }
                        }
                        row("Example") {
                            Text(plan.options == nil ? "—" : plan.text).lineLimit(2).truncationMode(.middle)
                                .foregroundStyle(Color.quietInk).help(plan.text)
                        }
                    }
                    fileSettings
                    postProcessing
                }.fixedSize(horizontal: false, vertical: true)
            }
            .scrollBounceBehavior(.basedOnSize).disabled(checking != nil)
            if sendJPEGs {
                Text("JPEGmini Pro may replace exported JPEGs depending on its settings.")
                    .font(.system(size: Style.small, weight: .medium)).foregroundStyle(Color.active)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                if lib.sheetSelection.count == 1, let photo = lib.sheetSelection.first {
                    Text(photo.name + (photo.virtualCopy == nil ? "" : " · Virtual copy"))
                        .font(.fileName(Style.body)).foregroundStyle(Color.quietInk).lineLimit(1)
                        .truncationMode(.middle).help(photo.name)
                }
                Spacer()
                if let reason {
                    Text(reason).foregroundStyle(Color.active).fixedSize(horizontal: false, vertical: true)
                }
                Button("Cancel") { checking?.cancel(); lib.sheet = nil }.keyboardShortcut(.cancelAction)
                Button(checking == nil ? photoCountLabel(lib.sheetSelection.count, verb: "Export") : "Checking…") {
                    guard let destination, var export = plan.options else { return }
                    export.jpegmini = sendJPEGs
                    checking = Task {
                        defer { checking = nil }
                        do {
                            let batch = try await lib.worker.prepareExport(lib.sheetSelection, catalogue: lib.photos,
                                                                          folder: destination, options: export)
                            try Task.checkCancellation()
                            if lib.sheet == .export { lib.export(batch) }
                        } catch {
                            if !Task.isCancelled, lib.sheet == .export { lib.error = error.localizedDescription }
                        }
                    }
                }
                .buttonStyle(StudioButtonStyle(primary: true)).keyboardShortcut(.defaultAction)
                .fixedSize().disabled(reason != nil || checking != nil)
            }
        }
        .padding(Style.margin)
        .foregroundStyle(Color.ink)
        .task {
            let available = await JPEGmini.application() != nil
            if !Task.isCancelled { jpegminiAvailable = available }
        }
        .task(id: options.format) {
            do {
                let result = try await options.example(lib.sheetSelection)
                if !Task.isCancelled { sample = .success(result) }
            } catch {
                if !Task.isCancelled { sample = .failure(error) }
            }
        }
        .onDisappear { checking?.cancel() }
        .onAppear {
            includeCredit = lib.sheetSelection.contains { !$0.photographer.isEmpty || !($0.copyright ?? "").isEmpty }
            if let previous = lib.previousExport { apply(previous.options) }
            else { options = defaults }
        }
    }

    private func apply(_ saved: ExportOptions) {
        options = saved
        start = String(saved.startNumber)
        limitSize = saved.maxJPEGBytes != nil
        kilobytes = String((saved.maxJPEGBytes ?? 1_000_000) / 1000)
        edgePreset = Self.edges.contains(saved.longEdge) ? saved.longEdge : nil
        customEdge = String(saved.longEdge == 0 ? 2048 : saved.longEdge)
    }

    private static let edges: [Int?] = [0, 1280, 2048, 3000, 4096, 6000, nil]

    @ViewBuilder private var fileSettings: some View {
        section("File settings") {
            row("Format") {
                StudioPicker("Format", selection: $options.format, options: ExportFormat.allCases) { $0.rawValue }
            }
            if options.format == .tiff {
                row("Space") {
                    StudioPicker("Colour space", selection: $options.space, options: ExportSpace.allCases) { $0.rawValue }
                    Text("16-bit").foregroundStyle(Color.quietInk)
                }
            }
            if includesJPEG {
                row(limitSize ? "Maximum" : "Quality") {
                    DevelopRail(limitSize ? "Maximum quality" : "Quality", value: $options.quality,
                                range: 0.1...1, neutral: 0.92, digits: 2, setting: true, unit: "%")
                    Text(options.quality, format: .percent.precision(.fractionLength(0))).accessibilityHidden(true)
                        .font(.figures(Style.body)).frame(width: 40, alignment: .trailing)
                }
                row("File size") {
                    Toggle("Limit to", isOn: $limitSize).accessibilityLabel("Limit JPEG file size")
                    StudioField("1000", text: $kilobytes).frame(width: 90).font(.figures(Style.body))
                        .accessibilityLabel("Maximum KB per JPEG")
                        .disabled(!limitSize)
                    Text("KB").foregroundStyle(Color.quietInk).help("1 KB = 1,000 bytes")
                }
                if limitSize {
                    row("") {
                        Text("Quality can drop to 10%. JPEGs that still exceed the limit won’t be written.")
                            .font(.system(size: 11)).foregroundStyle(Color.quietInk)
                    }
                }
            }
        }
        if resizes {
            section("Image sizing") {
                row("Long edge") {
                    StudioPicker("Long edge", selection: $edgePreset, options: Self.edges) { edge in
                        guard let edge else { return "Custom…" }
                        return edge == 0 ? "Full size" : "\(edge) px"
                    }
                    if edgePreset == nil {
                        StudioField("2048", text: $customEdge).frame(width: 76).font(.figures(Style.body))
                            .accessibilityLabel("Long edge in pixels")
                        Text("px").foregroundStyle(Color.quietInk)
                    }
                    if edgePreset != 0 {
                        Text("Don’t enlarge").font(.system(size: 11)).foregroundStyle(Color.quietInk)
                    }
                }
            }
        }
        section("Metadata") {
            if resizes {
                row(options.format == .tiff ? "TIFF" : "JPEG") {
                    Toggle("Include credit, copyright and keywords", isOn: $options.includeCredit)
                }
                row("") {
                    Text("Includes the capture time if known. Location, camera details and Develop settings stay private.")
                        .font(.system(size: Style.small)).foregroundStyle(Color.quietInk)
                }
            }
            if options.format.includesOriginal {
                if options.format == .raw {
                    row("Original RAW") {
                        Toggle("Include edits for Lightroom", isOn: $options.includeLightroomEdits)
                            .onChange(of: options.writesLightroomEdits, initial: true) { _, active in
                                if active && options.conflict == .replace { options.conflict = .skip }
                            }
                    }
                }
                row(options.format == .raw ? "" : "Original RAW") {
                    Text(options.writesLightroomEdits
                         ? "Choose a separate folder. Copies keep location data and include stars, credit and keywords. Edits go inside DNG copies or beside other RAWs. Colours look close, not identical. Transform, picks and rejects aren’t included."
                         : "Exact copies retain location data and embedded edits.")
                        .font(.system(size: Style.small)).foregroundStyle(Color.quietInk)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    private var postProcessing: some View {
        let available = includesJPEG && jpegminiAvailable
        return section("Post-processing") {
            row("Action") {
                StudioPicker("After export", selection: available ? $options.jpegmini : .constant(false),
                             options: [false, true]) { $0 ? "Open in JPEGmini Pro" : "Do nothing" }
                    .disabled(!available)
                if !available {
                    Text(includesJPEG ? "JPEGmini Pro was not found." : "JPEGmini Pro requires JPEGs.")
                        .font(.system(size: Style.small)).foregroundStyle(Color.quietInk).fixedSize()
                }
            }
        }
    }

    private func section<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        let open = !collapsed.contains(title)
        return VStack(spacing: 0) {
            Button {
                if open { collapsed.insert(title) } else { collapsed.remove(title) }
            } label: {
                // Starts where the fields start, as in the right column.
                HStack(spacing: 0) {
                    SectionTitle(title)
                    Spacer(minLength: 4)
                    DisclosureMark(open: open)
                }
                .padding(.leading, 106).frame(height: 28).contentShape(Rectangle())
            }
            .buttonStyle(BareButtonStyle()).accessibilityValue(open ? "Expanded" : "Collapsed")
            if open {
                VStack(alignment: .leading, spacing: 6) { content() }.padding(.bottom, 14)
            }
        }
    }

    private func row<Content: View>(_ label: String, @ViewBuilder content: () -> Content) -> some View {
        HStack(spacing: 10) {
            Text(label).foregroundStyle(Color.quietInk).frame(width: 96, alignment: .trailing)
            content()
        }.frame(maxWidth: .infinity, alignment: .leading)
    }
}
