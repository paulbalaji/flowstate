import SwiftUI
import Grain

/// Only unfinished settings belong to the project. The photos come from Library.
@MainActor @Observable final class ExportDraft {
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
    var mounts = 0
    /// Photos drawn in Export tell how large the others may get.
    var drawn = [ExportSample]()
}

struct ExportWorkspace: View {
    @Environment(\.workspaceAppearance) private var appearance
    @Bindable var lib: Library
    @Bindable var draft: ExportDraft
    @ViewState private var apps = ExportApp.recent
    @ViewState private var checking: Task<Void, Never>?
    private var managingPresets: Bool { lib.exportPresetAction != nil }
    @ViewState private var sample: Result<ExportOptions.Example, Error>?
    @ViewState private var includeCredit = false
    @ViewState private var restoring = true
    @ViewState private var suggestion: DeliveryBatch.Suggestion?
    @ViewState private var pendingReturn = false
    @ViewState private var warning: String?
    @ViewState private var existingFiles: String?
    @ViewState private var planned: (request: Destination, preview: DeliveryBatch.Preview)?
    @ViewState private var estimate: (request: Destination, size: ExportSize)?
    @ViewState private var drive: (request: Destination, room: DriveRoom)?
    @FocusState private var onPhoto: Bool

    private var photos: [Photo] { lib.selection }
    private var options: ExportOptions { draft.options }
    private var destination: URL? { draft.destination ?? suggestion?.folder }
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
            guard try !example.filenames(export).isEmpty else { return ("Nothing to export in this format", nil) }
            return (PhotoCount.fileLabel(example.count), export)
        } catch {
            return (error.localizedDescription, nil)
        }
    }

    private struct Listing: Equatable {
        let format: ExportFormat, ids: [Photo.ID]
    }
    private struct Destination: Equatable {
        let folder: URL?, options: ExportOptions?, photos: [Photo]
    }

    private var listing: Listing { Listing(format: options.format, ids: photos.map(\.id)) }
    private var request: Destination { Destination(folder: destination, options: preview.options, photos: photos) }

    private var selection: ImportedPhotos.Listing {
        (try? sample?.get().selection) ?? .init(export: photos)
    }

    private var proofs: DeliveryBatch.Preview? { planned?.request == request ? planned?.preview : nil }

    private var size: ExportSize? { estimate?.request == request ? estimate?.size : nil }

    var body: some View {
        GeometryReader { area in
            VStack(spacing: appearance.frame.divider) {
                HStack(spacing: appearance.frame.divider) {
                    ExportPicture(lib: lib, photos: photos, selection: selection, current: $lib.current,
                                  options: preview.options ?? options, paired: proofs?.paired ?? [:], names: proofs?.names ?? [:],
                                  skippedRaw: proofs?.skippedRaw ?? [], remove: { remove() },
                                  undo: lib.canUndoRemoval ? { lib.undoRemoval() } : nil, drawn: sampled)
                        .background {
                            // Return in a field can send focus here. On opening, arrows already
                            // browse the photos. A queued focus change can steal the first click.
                            Color.clear.focusable().focusEffectDisabled().focused($onPhoto)
                        }
                        .modifier(PanelSurface(appearance: appearance, dark: .well, kind: .stage))
                    settings.frame(width: min(340, max(282, area.size.width * 0.24)))
                        .modifier(PanelSurface(appearance: appearance))
                }
                footer.modifier(PanelSurface(appearance: appearance))
            }.padding(appearance.frame.edge)
        }
        .font(.system(size: Style.body)).foregroundStyle(Color.ink).background(appearance == .dark ? Color.well : .clear)
        .buttonStyle(StudioButtonStyle()).toggleStyle(StudioToggleStyle())
        .onAppear {
            includeCredit = photos.contains { !$0.photographer.isEmpty || !($0.copyright ?? "").isEmpty }
            if !draft.initialised {
                apply(lib.previousExport?.options ?? defaults)
                draft.initialised = true
            }
        }
        .task { apps = await ExportApp.suggestions() }
        .task { await restoreFolder() }
        .task(id: listing) { await examples() }
        .task(id: request) { await checkNames() }
        .task(id: Weight(request: request, prepared: proofs != nil, folder: room, drawn: draft.drawn, mounts: draft.mounts)) { await weigh() }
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
        } else if lib.previousExport == nil, draft.destination == nil {
            let choice = await DeliveryBatch.Suggestion.beside(lib.project.file)
            if !Task.isCancelled, draft.destination == nil { suggestion = choice }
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
        let request = request
        (estimate, drive) = (nil, nil)
        planned = nil
        warning = nil
        existingFiles = nil
        guard let settings = request.options else { return }
        do {
            guard let destination = request.folder, suggestion?.new != true else {
                let preview = try await DeliveryBatch.preview(request.photos, options: settings)
                try Task.checkCancellation()
                planned = (request, preview)
                return
            }
            try await Task.sleep(for: .milliseconds(140))
            let batch = try await lib.worker.prepareExport(request.photos, project: lib.photos, folder: destination, options: settings,
                                                           journal: Project.Journal(lib.project))
            try Task.checkCancellation()
            planned = (request, batch.preview)
            warning = batch.warning
            existingFiles = batch.existingFiles
        } catch { if !Task.isCancelled { warning = error.localizedDescription } }
    }

    private struct Weight: Equatable {
        let request: Destination, prepared: Bool, folder: URL?, drawn: [ExportSample], mounts: Int
    }

    /// The suggested folder isn't there yet. The one it goes into is on the same drive.
    private var room: URL? { draft.destination == nil && suggestion?.new == true ? destination?.deletingLastPathComponent() : destination }

    private func sampled(_ picture: CGImage, _ photo: Photo, _ edge: Int) async {
        guard includesJPEG, let sample = try? await lib.viewer.exportSample(picture, of: photo, edge: edge), !Task.isCancelled else { return }
        draft.drawn = draft.drawn.suffix(23) + [sample]
    }

    private func weigh() async {
        let request = request
        guard let files = proofs?.files, let settings = request.options else { return }
        let size = try? await lib.worker.exportSize(files, options: settings, drawn: draft.drawn)
        guard !Task.isCancelled else { return }
        estimate = size.map { (request, $0) }
        guard let room else { drive = nil; return }
        let free = await Library.driveRoom(room)
        if !Task.isCancelled { drive = free.map { (request, $0) } }
    }

    @ViewBuilder private var weight: some View {
        if let size {
            let room = drive?.request == request ? drive?.room : nil
            let label = size.label(room)
            Text(label).lineLimit(1).truncationMode(.tail).help(label)
                .foregroundStyle(size.crowds(room) ? Color.warning : appearance.caption)
        }
    }

    private func remove() {
        let set = photos
        guard set.count > 1, let index = set.firstIndex(where: { $0.id == lib.current }) else { return }
        lib.removedFromExport.append(set[index].id)
        lib.selected.remove(set[index].id)
        lib.current = set[index + 1 < set.count ? index + 1 : index - 1].id
    }

    private var settings: some View {
        ScrollView {
            VStack(spacing: 0) {
                ExportPresets(lib: lib, settings: preview.options, defaults: defaults, selected: $draft.preset, apply: apply)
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
            }
            .padding(.horizontal, Style.edge)
            .padding(.top, Style.edge - appearance.frame.edge / 2)
            .padding(.bottom, Style.edge)
        }
        .scrollBounceBehavior(.basedOnSize)
        .disabled(checking != nil)
        .onSubmit { lib.keyboard.view?.window?.makeFirstResponder(nil); onPhoto = true }
    }

    @ViewBuilder private func previousActions(_ folder: URL) -> some View {
        Button("Export Again") { lib.sheet = nil; lib.exportAgain() }
            .disabled(photos.isEmpty)
            .help("Use the current Library selection and the previous settings")
        Button("Show in Finder") { Finder.show(folder) }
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
        }
    }

    private var location: some View {
        section("Destination") {
            row("Folder") {
                Text(destination?.folderLabel ?? "No folder")
                    .font(.fileName(Style.body)).lineLimit(1).truncationMode(.head).help(destination?.path ?? "Choose a folder")
                Spacer(minLength: 0)
                Button(destination == nil ? "Choose…" : "Change…") {
                    let panel = NSOpenPanel()
                    panel.canChooseFiles = false
                    panel.canChooseDirectories = true
                    panel.canCreateDirectories = true
                    panel.directoryURL = suggestion?.new == true ? destination?.deletingLastPathComponent() : destination
                    panel.prompt = "Choose"
                    if panel.runModal() == .OK { suggestion = nil; draft.destination = panel.url }
                }.accessibilityLabel("Choose export folder")
            }
            row("If it exists") {
                StudioPicker("Existing files", selection: $draft.options.conflict,
                             options: ExportConflict.allCases) { $0 == .number ? "Number" : $0.rawValue }
            }
        }
    }

    private var reason: String? {
        if photos.isEmpty { return "No photos selected." }
        if lib.job != nil { return "Finish the current job before exporting." }
        if managingPresets { return "Finish editing the preset." }
        if restoring { return "Checking export folder…" }
        if destination == nil { return lib.exportNotice ?? "Choose an export folder." }
        return preview.options == nil ? preview.text : nil
    }

    private var changed: Bool {
        let saved = lib.previousExport?.options ?? defaults
        return options != saved || draft.start != String(saved.startNumber)
            || draft.limitSize != (saved.maxJPEGBytes != nil)
            || draft.kilobytes != String((saved.maxJPEGBytes ?? 1_000_000) / 1000)
            || draft.edgePreset == nil && draft.customEdge != String(saved.longEdge)
            || draft.edgePreset.map { $0 != saved.longEdge } == true
            || draft.destination != nil && draft.destination != lib.previousExport?.folder
    }

    @ViewBuilder private var appAdvice: some View {
        if resizes, case .application(let app) = options.action {
            Text("\(app.name) may change the exported files.").captionInk()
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

    @ViewBuilder private var total: some View {
        if let missing = photos.first(where: { lib.issue(for: $0) != nil }) {
            Text(missing.name + "  ·  Original unavailable").lineLimit(1).truncationMode(.middle).foregroundStyle(Color.warning)
        } else { Text(proofs.map { PhotoCount.fileLabel($0.files.count) } ?? preview.text).lineLimit(1).truncationMode(.middle) }
        if warning == nil, let suggestion {
            Text("·  Exports beside your project").fixedSize().help(suggestion.folder.path)
        }
    }

    private var footer: some View {
        HStack {
            if reason != nil { Spacer(minLength: 4) }
            VStack(alignment: .leading, spacing: 3) {
                if let reason { Text(reason) }
                else {
                    ViewThatFits(in: .horizontal) {
                        HStack { total; if size != nil { Text("·").accessibilityHidden(true) }; weight }
                        VStack(alignment: .leading, spacing: 3) { HStack { total }; weight }
                    }
                    if let skipped = proofs?.skippedRaw, !skipped.isEmpty {
                        Text(PhotoCount.skippedRaw(skipped.count)).foregroundStyle(Color.warning)
                    }
                    if let warning {
                        HStack {
                            Text(warning).lineLimit(2).truncationMode(.middle).help(warning)
                            if let existingFiles { Text(existingFiles).fixedSize() }
                        }.foregroundStyle(Color.warning)
                    }
                }
                appAdvice
            }
            if reason == nil { Spacer(minLength: 4) }
            if changed {
                Button("Discard and close") { checking?.cancel(); lib.exportDraft = nil; lib.sheet = nil }
                    .help("Discard these export settings and go back")
            }
            Button(checking == nil ? "Export " + PhotoCount(files: photos.count, pairs: selection.jpeg.count).short : "Checking…", action: submit)
                .buttonStyle(StudioButtonStyle(primary: true, primaryFill: appearance.primaryFill)).fixedSize()
                .disabled(checking != nil || photos.isEmpty || lib.job != nil || managingPresets
                          || (!restoring && sample != nil && reason != nil))
        }.padding(Style.edge)
    }

    private func submit() {
        guard checking == nil, lib.job == nil, lib.error == nil, lib.replacement == nil, !managingPresets else { return }
        if restoring || sample == nil { pendingReturn = true; return }
        guard let destination, let export = preview.options, !photos.isEmpty else { return }
        let targets = photos, suggestion = suggestion, reviewed = proofs?.skippedRaw ?? []
        checking = Task {
            defer { checking = nil }
            do {
                try await suggestion?.confirm()
                let batch = try await lib.worker.prepareExport(targets, project: lib.photos, folder: destination, options: export,
                                                               journal: Project.Journal(lib.project))
                let checked = await lib.checkingRoom(batch)
                try Task.checkCancellation()
                guard lib.page == .export, lib.exportDraft === draft, targets.map(\.id) == photos.map(\.id) else { return }
                if let suggestion, batch.folder.path != suggestion.folder.path {
                    throw Failure("The export folder has changed. Choose another folder.")
                }
                lib.export(checked, reviewed: reviewed)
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
                    Text("16-bit").captionInk()
                }
            }
            if includesJPEG {
                row(draft.limitSize ? "Maximum" : "Quality") {
                    DevelopRail(draft.limitSize ? "Maximum quality" : "Quality", value: $draft.options.quality,
                                range: 0.1...1, neutral: defaults.quality, digits: 2, setting: true, unit: "%")
                    Text(options.quality, format: .percent.precision(.fractionLength(0))).accessibilityHidden(true)
                        .font(.figures(Style.body)).frame(width: 40, alignment: .trailing)
                }
                row("File size") {
                    Toggle("Limit to", isOn: $draft.limitSize).accessibilityLabel("Limit JPEG file size")
                    StudioField("1000", text: $draft.kilobytes).frame(width: 55).font(.figures(Style.body))
                        .accessibilityLabel("Maximum KB per JPEG")
                        .disabled(!draft.limitSize)
                    Text("KB").captionInk().help("1 KB = 1,000 bytes")
                }
                if draft.limitSize {
                    row("") {
                        Text("Quality can drop to 10%. JPEGs that still exceed the limit won’t be written.")
                            .font(.system(size: 11)).captionInk()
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
                        Text("px").captionInk()
                    }
                    if draft.edgePreset != nil, draft.edgePreset != 0 {
                        Text("Never enlarged").font(.system(size: 11)).captionInk()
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
                        .font(.system(size: Style.small)).captionInk()
                }
            }
            if options.format.includesOriginal {
                row(options.format == .raw ? "" : "Original RAW") {
                    Text(photos.contains { $0.isRaw && $0.displayCapture != $0.capture }
                         ? "RAW copies carry the time you corrected. Your originals don’t change. Copies keep location data and embedded edits."
                         : "RAW copies keep location data and embedded edits.")
                        .font(.system(size: Style.small)).captionInk()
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
                // Account for the outer frame so the metadata note fits at 500 pt.
                VStack(alignment: .leading, spacing: 4) { content() }
                    .padding(.bottom, max(2, 8 - appearance.frame.edge))
            }
        }
    }

    private static let labelWidth: CGFloat = 76

    private func row<Content: View>(_ label: String, @ViewBuilder content: () -> Content) -> some View {
        HStack(spacing: 6) {
            if !label.isEmpty { Text(label).captionInk().frame(width: Self.labelWidth, alignment: .trailing) }
            content()
        }.frame(maxWidth: .infinity, alignment: .leading)
    }
}
