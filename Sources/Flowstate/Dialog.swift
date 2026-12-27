import SwiftUI
import Grain

struct Dialog: View {
    let lib: Library
    let sheet: Sheet
    @ViewState private var name = ""
    /// The collection to rename. The place on show can change behind the dialogue.
    @ViewState private var collection = ""
    @ViewState private var destination: URL?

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
        case .ingest, .statistics, .findOriginals, .copySettings, .syncSettings, .export: ""
        case .smart: "New smart collection"
        case .album: "New collection"
        case .credit: "Photographer"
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
            if sheet == .album || sheet == .credit { Text(photoCountLabel(lib.sheetSelection.count)).foregroundStyle(Color.quietInk) }
            Spacer()
            Button("Cancel") { lib.sheet = nil }.keyboardShortcut(.cancelAction)
            Button("Save") {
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
                Text("Adjust \(plan?.targets.count ?? 0) selected frames from \(suggestion.targetSerial) only.")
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
        VStack(alignment: .leading, spacing: 13) {
            switch sheet {
            case .ingest, .statistics, .findOriginals, .copySettings, .syncSettings, .export: EmptyView()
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
                    StudioField("yyyy:MM:dd HH:mm:ss", text: $target).onAppear { target = lib.sheetSource?.displayCapture ?? "" }
                }
                if mode == .events {
                    SharedEventFields(selection: lib.sheetSelection, engine: lib.viewer, originalRevision: lib.originalRevision, events: $events)
                }
            case .credit:
                StudioField("Photographer", text: $name).help("Leave it empty to remove the credit")
                    .onAppear { name = lib.sheetSource?.photographer ?? "" }
            }
        }
    }

    private var smartNameTaken: Bool {
        let value = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return lib.savedFilters.contains { $0.name.localizedCaseInsensitiveCompare(value) == .orderedSame }
    }

    private func valid(_ plan: TimePlan?) -> Bool {
        switch sheet {
        case .ingest, .statistics, .findOriginals, .copySettings, .syncSettings, .export: false
        case .time: plan != nil
        case .smart: !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !smartNameTaken
        case .rename: !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !lib.albums.contains(name.trimmingCharacters(in: .whitespacesAndNewlines))
        case .album: !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        case .credit: true
        }
    }

    private func submit(_ plan: TimePlan?) {
        defer { lib.sheet = nil }
        let value = name.trimmingCharacters(in: .whitespacesAndNewlines)
        switch sheet {
        case .ingest, .statistics, .findOriginals, .copySettings, .syncSettings, .export: break
        case .album: lib.change(lib.sheetTargets) { $0.albums.insert(value) }
        case .smart: lib.saveFilter(named: value)
        case .time:
            if let plan { lib.change(plan.targets) { plan.correction.apply(to: &$0) } }
        case .rename: lib.replaceCollection(collection, with: value)
        case .credit: lib.change(lib.sheetTargets) { $0.photographer = value }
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
    @ViewState private var openInJPEGmini = false

    private var renaming: Bool { !options.prefix.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    private var includesJPEG: Bool { options.format.includesJPEG }
    private var resizes: Bool { includesJPEG || options.format == .tiff }
    private var sendJPEGs: Bool { includesJPEG && jpegminiAvailable && openInJPEGmini }

    private var preview: (text: String, options: ExportOptions?) {
        var export = options
        if renaming {
            guard let number = Int(start) else { return ("Enter a valid starting number.", nil) }
            export.startNumber = number
        }
        if includesJPEG {
            if limitSize {
                guard let kb = Int(kilobytes), let bytes = ExportOptions.byteLimit(kilobytes: kb) else {
                    return ("File Settings · Enter a positive whole number of KB.", nil)
                }
                export.maxJPEGBytes = bytes
            }
        }
        if resizes {
            if let edgePreset {
                export.longEdge = edgePreset
            } else {
                guard let edge = Int(customEdge), (1...100_000).contains(edge) else {
                    return ("Image Sizing · Enter a long edge from 1 to 100,000 px.", nil)
                }
                export.longEdge = edge
            }
        }
        do {
            let names = try export.filenames(lib.selection)
            guard let first = names.first else { return ("Nothing to export in this format", nil) }
            let label = names.count == 1 ? first : "\(names.count) files  ·  " + names.prefix(2).joined(separator: ", ")
            return (label, export)
        } catch {
            return (error.localizedDescription, nil)
        }
    }

    var body: some View {
        let plan = preview
        VStack(alignment: .leading, spacing: 8) {
            Text(photoCountLabel(lib.selected.count, verb: "Export")).font(.system(size: Style.title, weight: .medium))
            ScrollView {
                VStack(spacing: 1) {
                    section("Export Location") {
                        row("Folder") {
                            Text(destination?.path ?? "Choose a folder on the left")
                                .lineLimit(2).truncationMode(.middle).help(destination?.path ?? "Choose a folder")
                        }
                        row("Existing files") { Text("Skip").foregroundStyle(Color.quietInk) }
                    }
                    section("File Naming") {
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
            .scrollBounceBehavior(.basedOnSize).overlay(alignment: .bottom) { ScrollFade() }
            if plan.options == nil {
                Text(plan.text).foregroundStyle(Color.warning).fixedSize(horizontal: false, vertical: true)
            }
            if sendJPEGs {
                Text("JPEGmini Pro may replace exported JPEGs depending on its settings.")
                    .font(.system(size: 11, weight: .medium)).foregroundStyle(Color.ink)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Spacer()
                Button("Cancel") { lib.sheet = nil }.keyboardShortcut(.cancelAction)
                Button("Export") {
                    guard let destination, let export = plan.options else { return }
                    if includesJPEG && jpegminiAvailable { rememberJPEGmini = openInJPEGmini }
                    lib.sheet = nil
                    lib.export(to: destination, options: export, openInJPEGmini: sendJPEGs)
                }
                .buttonStyle(StudioButtonStyle(primary: true)).keyboardShortcut(.defaultAction)
                .disabled(destination == nil || plan.options == nil)
            }
        }
        .padding(14)
        .onAppear {
            jpegminiAvailable = JPEGmini.application != nil
            openInJPEGmini = jpegminiAvailable && rememberJPEGmini
        }
    }

    @ViewBuilder private var fileSettings: some View {
        section("File Settings") {
            row("Format") {
                StudioPicker("Format", selection: $options.format, options: ExportFormat.allCases) { $0.rawValue }
            }
            if options.format == .tiff {
                row("Colour space") {
                    StudioPicker("Colour space", selection: $options.space, options: ExportSpace.allCases) { $0.rawValue }
                    Text("16-bit").foregroundStyle(.secondary)
                }
            }
            if includesJPEG {
                row(limitSize ? "Max quality" : "JPEG quality") {
                    DevelopRail(limitSize ? "Maximum quality" : "Quality", value: $options.quality,
                                range: 0.1...1, neutral: 0.92, digits: 2, setting: true)
                    Text(options.quality, format: .percent.precision(.fractionLength(0)))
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
            section("Image Sizing") {
                row("Long edge") {
                    StudioPicker("Long edge", selection: $edgePreset, options: [0, 1280, 2048, 3000, 4096, 6000, nil]) { edge in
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
                row(options.format == .tiff ? "TIFF" : "JPEG") { Text("Omit source EXIF and Develop settings.") }
            }
            if options.format.includesOriginal {
                row("Original RAW") {
                    Text("Exact copies retain location data and embedded edits.").foregroundStyle(Color.ink)
                }
            }
        }
    }

    private var postProcessing: some View {
        let available = includesJPEG && jpegminiAvailable
        return section("Post-Processing") {
            row("After Export") {
                StudioPicker("After Export", selection: available ? $openInJPEGmini : .constant(false),
                             options: [false, true]) { $0 ? "Open in JPEGmini Pro" : "Do Nothing" }
                    .disabled(!available)
                if !available {
                    Text(includesJPEG ? "JPEGmini Pro was not found." : "JPEGmini Pro requires JPEGs.")
                        .font(.system(size: 11)).foregroundStyle(Color.quietInk).fixedSize()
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
