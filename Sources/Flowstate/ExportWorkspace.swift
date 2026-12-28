import SwiftUI
import Grain

/// A draft belongs to the project. Returning from Develop keeps the set and reads its edits again.
@MainActor @Observable final class ExportDraft {
    private(set) var ids = [Photo.ID]()
    var current: Photo.ID?
    var removed = [Photo.ID]()
    var destination: URL?
    var options = ExportOptions()
    var start = "1"
    var limitSize = false
    var kilobytes = "1000"
    var edgePreset: Int? = 0
    var customEdge = "2048"
    var preset: String?
    var collapsed = Set<String>()
    var initialised = false

    func undoRemoval() {
        if let id = removed.popLast() { current = id }
    }

    func move(_ step: Int) {
        let excluded = Set(removed)
        let strip = ids.filter { !excluded.contains($0) }
        guard let index = strip.firstIndex(where: { $0 == current }), strip.indices.contains(index + step) else { return }
        current = strip[index + step]
    }

    func select(_ photos: [Photo], active: Photo.ID?) {
        ids = photos.map(\.id)
        current = active.flatMap { ids.contains($0) ? $0 : nil } ?? ids.first
        removed = []
    }
}

struct ExportWorkspace: View {
    let lib: Library
    @Bindable var draft: ExportDraft
    @ViewState private var apps = ExportApp.recent
    @ViewState private var checking: Task<Void, Never>?
    @ViewState private var managingPresets = false
    @ViewState private var sample: Result<ExportOptions.Example, Error>?
    @ViewState private var includeCredit = false
    @ViewState private var restoring = true
    @ViewState private var pendingReturn = false
    @ViewState private var warning: String?
    @ViewState private var names = [Photo.ID: String]()
    @ViewState private var paired = [Photo.ID: Photo]()
    @FocusState private var onPhoto: Bool

    private var photos: [Photo] {
        let excluded = Set(draft.removed)
        return lib.sheetSelection.filter { !excluded.contains($0.id) }
    }
    private var options: ExportOptions { draft.options }
    private var destination: URL? { draft.destination }
    private var defaults: ExportOptions {
        var settings = ExportOptions()
        settings.includeCredit = includeCredit
        settings.afterExport = .saved
        return settings
    }

    private var renaming: Bool { !options.prefix.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    private var includesJPEG: Bool { options.format.includesJPEG }
    private var resizes: Bool { includesJPEG || options.format == .tiff }

    private var preview: (text: String, options: ExportOptions?) {
        var export = options
        export.maxJPEGBytes = nil
        if renaming {
            guard let number = Int(draft.start) else { return ("Enter a valid starting number.", nil) }
            export.startNumber = number
        }
        if includesJPEG {
            if draft.limitSize {
                guard let kb = Int(draft.kilobytes), let bytes = ExportOptions.byteLimit(kilobytes: kb) else {
                    return ("Enter a positive whole number of KB.", nil)
                }
                export.maxJPEGBytes = bytes
            }
        }
        if resizes {
            if let edgePreset = draft.edgePreset {
                export.longEdge = edgePreset
            } else {
                guard let edge = Int(draft.customEdge), (1...100_000).contains(edge) else {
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

    private struct Listing: Equatable {
        let format: ExportFormat, removed: [Photo.ID]
    }
    private struct Destination: Equatable {
        let folder: URL?, options: ExportOptions?, removed: [Photo.ID]
    }

    private var listing: Listing { Listing(format: options.format, removed: draft.removed) }
    private var request: Destination { Destination(folder: destination, options: preview.options, removed: draft.removed) }

    var body: some View {
        GeometryReader { area in
            VStack(spacing: 1) {
                HStack(spacing: 1) {
                    ExportPicture(lib: lib, photos: photos, current: $draft.current,
                                  options: preview.options ?? options, paired: paired, names: names, remove: { remove() },
                                  undo: draft.removed.isEmpty ? nil : { draft.undoRemoval() })
                        .focusable().focusEffectDisabled().focused($onPhoto)
                        .takesKeys(lib.keyboard) { if lib.sheet == .export { onPhoto = true } }
                    settings.frame(width: min(340, max(282, area.size.width * 0.24)))
                }
                footer
            }
        }
        .font(.system(size: Style.body)).foregroundStyle(Color.ink).background(Color.well)
        .buttonStyle(StudioButtonStyle()).toggleStyle(StudioToggleStyle())
        .onAppear {
            includeCredit = lib.sheetSelection.contains { !$0.photographer.isEmpty || !($0.copyright ?? "").isEmpty }
            if !draft.initialised {
                apply(lib.previousExport?.options ?? defaults)
                draft.initialised = true
            }
        }
        .task { apps = await ExportApp.suggestions() }
        .task { await restoreFolder() }
        .task(id: listing) { await examples() }
        .task(id: request) { await checkNames() }
        .onChange(of: options.writesLightroomEdits, initial: true) {
            if options.writesLightroomEdits && options.conflict == .replace { draft.options.conflict = .skip }
        }
        .onChange(of: lib.exportAsked, initial: true) {
            if lib.exportAsked { lib.exportAsked = false; submit() }
        }
        .onChange(of: restoring || sample == nil) {
            if pendingReturn, !restoring, sample != nil { pendingReturn = false; submit() }
        }
        .onDisappear { checking?.cancel() }
    }

    private func restoreFolder() async {
        if lib.exportNotice != nil { draft.destination = nil }
        else if let previous = lib.previousExport, destination == nil || destination == previous.folder {
            let folder = await previous.availableFolder()
            if !Task.isCancelled, destination == nil || destination == previous.folder { draft.destination = folder }
        }
        restoring = false
    }

    private func examples() async {
        sample = nil
        do {
            let result = try await options.example(photos)
            if !Task.isCancelled { sample = .success(result) }
        } catch {
            if !Task.isCancelled { sample = .failure(error) }
        }
    }

    private func checkNames() async {
        names = [:]
        paired = [:]
        warning = nil
        guard let destination, let settings = preview.options else { return }
        do {
            try await Task.sleep(for: .milliseconds(140))
            let batch = try await lib.worker.prepareExport(photos, catalogue: lib.photos, folder: destination, options: settings)
            try Task.checkCancellation()
            names = batch.names
            paired = batch.paired
            warning = batch.warning
        } catch { if !Task.isCancelled { warning = error.localizedDescription } }
    }

    private func remove() {
        let set = photos
        guard set.count > 1, let index = set.firstIndex(where: { $0.id == draft.current }) else { return }
        draft.removed.append(set[index].id)
        draft.current = set[index + 1 < set.count ? index + 1 : index - 1].id
    }

    private var settings: some View {
        ScrollView {
            VStack(spacing: 0) {
                ExportPresets(settings: preview.options, defaults: defaults, managing: $managingPresets, selected: $draft.preset, apply: apply)
                fileSettings
                naming
                location
                metadata
                postProcessing
                if let previous = lib.previousExport {
                    section("Previous export") {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(previous.options.format.rawValue + "  ·  " + previous.folder.folderLabel)
                                .lineLimit(1).truncationMode(.middle).help(previous.folder.path)
                            ViewThatFits(in: .horizontal) {
                                HStack { previousActions(previous.folder) }
                                VStack(alignment: .leading) { previousActions(previous.folder) }
                            }
                        }.frame(maxWidth: .infinity, alignment: .leading).padding(.leading, Self.labelWidth + 6)
                    }
                }
            }.padding(Style.edge)
        }
        .scrollBounceBehavior(.basedOnSize).background(Color.panel)
        .disabled(checking != nil)
        .onSubmit { lib.keyboard.view?.window?.makeFirstResponder(nil); onPhoto = true }
    }

    @ViewBuilder private func previousActions(_ folder: URL) -> some View {
        Button("Export Again") { lib.sheet = nil; lib.exportAgain() }
            .help("Use the current Library selection and the previous settings")
        Button("Show in Finder") { Finder.show(folder) }
    }

    private var exampleName: String {
        guard let example = try? sample?.get(), let options = preview.options,
              let first = try? example.filenames(options).first else { return "—" }
        return first
    }

    private var naming: some View {
        section("File naming") {
            row("Prefix") {
                StudioField("Keep original names", text: $draft.options.prefix).accessibilityLabel("Filename prefix")
            }
            if renaming {
                row("Start at") {
                    StudioField("1", text: $draft.start).frame(width: 56)
                        .font(.figures(Style.body)).accessibilityLabel("Start number")
                    Toggle("Four digits", isOn: $draft.options.padSequence)
                }
            }
            row("Example") {
                Text(preview.options == nil ? "—" : exampleName).lineLimit(1).truncationMode(.middle)
                    .foregroundStyle(Color.quietInk).help(preview.text)
            }
        }
    }

    private var location: some View {
        section("Destination") {
            row("Folder") {
                Text(destination?.folderLabel ?? "None selected")
                    .font(.fileName(Style.body)).lineLimit(1).truncationMode(.head).help(destination?.path ?? "Choose a folder")
                Spacer(minLength: 0)
                Button("Change…") {
                    let panel = NSOpenPanel()
                    panel.canChooseFiles = false
                    panel.canChooseDirectories = true
                    panel.canCreateDirectories = true
                    panel.directoryURL = destination
                    panel.prompt = "Choose"
                    if panel.runModal() == .OK { draft.destination = panel.url }
                }.accessibilityLabel("Choose export folder")
            }
            row("If it exists") {
                StudioPicker("Existing files", selection: $draft.options.conflict,
                             options: options.writesLightroomEdits ? [.skip, .number] : ExportConflict.allCases) { $0 == .number ? "Number" : $0.rawValue }
            }
        }
    }

    private var reason: String? {
        if lib.job != nil { return "Finish the current job before exporting." }
        if managingPresets { return "Finish editing the preset." }
        if restoring { return "Checking export folder…" }
        if destination == nil { return lib.exportNotice ?? "Choose a folder." }
        return preview.options == nil ? preview.text : nil
    }

    private var changed: Bool {
        let saved = lib.previousExport?.options ?? defaults
        return !draft.removed.isEmpty || options != saved || draft.start != String(saved.startNumber)
            || draft.limitSize != (saved.maxJPEGBytes != nil)
            || draft.kilobytes != String((saved.maxJPEGBytes ?? 1_000_000) / 1000)
            || draft.edgePreset == nil && draft.customEdge != String(saved.longEdge)
            || draft.edgePreset.map { $0 != saved.longEdge } == true
            || destination != nil && destination != lib.previousExport?.folder
    }

    @ViewBuilder private var appAdvice: some View {
        if resizes, case .application(let app) = options.action {
            Text("\(app.name) may change the exported files.").foregroundStyle(Color.quietInk)
            if app.identifier == ExportApp.jpegmini.identifier, options.format == .jpeg, !draft.limitSize, options.quality < 1 {
                let tip = "JPEGmini compresses these photos again. Start from 100% for the best result."
                HStack(spacing: 6) {
                    Text(tip).accessibilityHidden(true)
                    Button("Use 100%") {
                        draft.options.quality = 1
                        onPhoto = true
                    }.fixedSize().accessibilityValue(tip)
                }
            }
        }
    }

    private var footer: some View {
        HStack {
            VStack(alignment: .leading, spacing: 3) {
                if let reason { Text(reason) }
                else {
                    if let missing = photos.first(where: { lib.issue(for: $0) != nil }) {
                        Text(missing.name + "  ·  Original unavailable").lineLimit(1).truncationMode(.middle).foregroundStyle(Color.warning)
                    } else { Text(preview.text).lineLimit(1).truncationMode(.middle) }
                    if let warning { Text(warning).foregroundStyle(Color.warning).lineLimit(2).help(warning) }
                }
                appAdvice
            }
            Spacer(minLength: 4)
            if changed {
                Button("Clear") { checking?.cancel(); lib.exportDraft = nil; lib.sheet = nil }
                    .help("Discard these export settings and go back")
            }
            Button(checking == nil ? photoCountLabel(photos.count, verb: "Export") : "Checking…", action: submit)
                .buttonStyle(StudioButtonStyle(primary: true)).fixedSize()
                .disabled(checking != nil || photos.isEmpty || lib.job != nil || managingPresets
                          || (!restoring && sample != nil && reason != nil))
        }.padding(Style.edge).background(Color.panel)
    }

    private func submit() {
        guard checking == nil, lib.job == nil, lib.error == nil, lib.replacement == nil, !managingPresets else { return }
        if restoring || sample == nil { pendingReturn = true; return }
        guard let destination, let export = preview.options, !photos.isEmpty else { return }
        let targets = photos
        checking = Task {
            defer { checking = nil }
            do {
                let batch = try await lib.worker.prepareExport(targets, catalogue: lib.photos, folder: destination, options: export)
                try Task.checkCancellation()
                guard lib.page == .export, lib.exportDraft === draft, targets.map(\.id) == photos.map(\.id) else { return }
                lib.export(batch)
            } catch {
                if !Task.isCancelled, lib.page == .export { lib.error = error.localizedDescription }
            }
        }
    }

    private func apply(_ saved: ExportOptions) {
        draft.options = saved
        draft.start = String(saved.startNumber)
        draft.limitSize = saved.maxJPEGBytes != nil
        draft.kilobytes = String((saved.maxJPEGBytes ?? 1_000_000) / 1000)
        draft.edgePreset = Self.edges.contains(saved.longEdge) ? saved.longEdge : nil
        draft.customEdge = String(saved.longEdge == 0 ? 2048 : saved.longEdge)
    }

    private static let edges: [Int?] = [0, 1280, 2048, 3000, 4096, 6000, nil]

    @ViewBuilder private var fileSettings: some View {
        section("File settings") {
            row("Format") {
                StudioPicker("Format", selection: $draft.options.format, options: ExportFormat.allCases) { $0.rawValue }
            }
            if options.format == .tiff {
                row("Space") {
                    StudioPicker("Colour space", selection: $draft.options.space, options: ExportSpace.allCases) { $0.rawValue }
                    Text("16-bit").foregroundStyle(Color.quietInk)
                }
            }
            if includesJPEG {
                row(draft.limitSize ? "Maximum" : "Quality") {
                    DevelopRail(draft.limitSize ? "Maximum quality" : "Quality", value: $draft.options.quality,
                                range: 0.1...1, neutral: 0.92, digits: 2, setting: true, unit: "%")
                    Text(options.quality, format: .percent.precision(.fractionLength(0))).accessibilityHidden(true)
                        .font(.figures(Style.body)).frame(width: 40, alignment: .trailing)
                }
                row("File size") {
                    Toggle("Limit to", isOn: $draft.limitSize).accessibilityLabel("Limit JPEG file size")
                    StudioField("1000", text: $draft.kilobytes).frame(width: 55).font(.figures(Style.body))
                        .accessibilityLabel("Maximum KB per JPEG")
                        .disabled(!draft.limitSize)
                    Text("KB").foregroundStyle(Color.quietInk).help("1 KB = 1,000 bytes")
                }
                if draft.limitSize {
                    row("") {
                        Text("Quality can drop to 10%. JPEGs that still exceed the limit won’t be written.")
                            .font(.system(size: 11)).foregroundStyle(Color.quietInk)
                    }
                }
            }
            if resizes {
                row("Long edge") {
                    StudioPicker("Long edge", selection: $draft.edgePreset, options: Self.edges) { edge in
                        guard let edge else { return "Custom…" }
                        return edge == 0 ? "Full size" : "\(edge) px"
                    }
                    if draft.edgePreset == nil {
                        StudioField("2048", text: $draft.customEdge).frame(width: 76).font(.figures(Style.body))
                            .accessibilityLabel("Long edge in pixels")
                        Text("px").foregroundStyle(Color.quietInk)
                    }
                    if draft.edgePreset != nil, draft.edgePreset != 0 {
                        Text("Never enlarged").font(.system(size: 11)).foregroundStyle(Color.quietInk)
                    }
                }
            }
        }
    }

    private var metadata: some View {
        section("Metadata") {
            if resizes {
                row("") {
                    Toggle("Include credit, copyright and keywords", isOn: $draft.options.includeCredit)
                }
                row("") {
                    Text("Includes the capture time if known. Location, camera details and Develop settings stay private.")
                        .font(.system(size: Style.small)).foregroundStyle(Color.quietInk)
                }
            }
            if options.format.includesOriginal {
                if options.format == .raw {
                    row("") {
                        Toggle("Include edits for Lightroom", isOn: $draft.options.includeLightroomEdits)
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

    @ViewBuilder private var postProcessing: some View {
        if resizes {
            section("Post-processing") {
                row("After export") {
                    let selection = Binding<AfterExport?>(get: { options.action }, set: { value in
                        if let value { draft.options.afterExport = value; return }
                        do {
                            if let app = try ExportApp.choose() { draft.options.afterExport = .application(app) }
                        } catch { lib.error = error.localizedDescription }
                    })
                    StudioPicker("After export", selection: selection, options: actions) { $0?.title ?? "Choose app…" }
                        .help(appPath ?? options.action.title)
                }
            }
        }
    }

    private var appPath: String? {
        if case .application(let app) = options.action { return app.path }
        return nil
    }

    private var actions: [AfterExport?] {
        var choices: [AfterExport?] = [.nothing, .finder]
        if case .application(let app) = options.action, !apps.contains(app) { choices.append(options.action) }
        for app in apps { choices.append(.application(app)) }
        return choices + [nil]
    }

    private func section<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        let open = !draft.collapsed.contains(title)
        return VStack(spacing: 0) {
            Hairline()
            Button {
                if open { draft.collapsed.insert(title) } else { draft.collapsed.remove(title) }
            } label: {
                HStack(spacing: 0) {
                    SectionTitle(title)
                    Spacer(minLength: 4)
                    DisclosureMark(open: open)
                }
                .frame(height: 28).contentShape(Rectangle())
            }
            .buttonStyle(BareButtonStyle()).accessibilityValue(open ? "Expanded" : "Collapsed")
            if open {
                VStack(alignment: .leading, spacing: 4) { content() }.padding(.bottom, 8)
            }
        }
    }

    private static let labelWidth: CGFloat = 76

    private func row<Content: View>(_ label: String, @ViewBuilder content: () -> Content) -> some View {
        HStack(spacing: 6) {
            if !label.isEmpty { Text(label).foregroundStyle(Color.quietInk).frame(width: Self.labelWidth, alignment: .trailing) }
            content()
        }.frame(maxWidth: .infinity, alignment: .leading)
    }
}
