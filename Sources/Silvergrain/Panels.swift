import SwiftUI
import Grain

struct SectionTitle: View {
    let text: String
    init(_ text: String) { self.text = text }
    var body: some View {
        Text(text).font(.system(size: Style.heading, weight: .medium)).foregroundStyle(Color.ink).lineLimit(1)
    }
}

struct Sidebar: View {
    @Bindable var lib: Library
    @ViewState private var addingToCollection = false
    @ViewState private var history = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Style.current.sheetGap) {
                TextField("", text: $lib.filter.search).textFieldStyle(StudioFieldStyle())
                    .overlay(alignment: .leading) {
                        // AppKit draws its own placeholder too dark to read here.
                        if lib.filter.search.isEmpty {
                            Text("Search photos, tags…").foregroundStyle(Color.quietInk).lineLimit(1)
                                .padding(.horizontal, 7).allowsHitTesting(false).accessibilityHidden(true)
                        }
                    }
                    .accessibilityLabel("Search photos, tags…")
                    .padding(.horizontal, Style.current.sections == .sheets ? 6 : 10).padding(.vertical, 4)
                if lib.develop {
                    SidebarSection { PresetPanel(lib: lib) }
                    if let photo = lib.active, let steps = lib.history[photo.id], !steps.isEmpty {
                        SidebarSection {
                        Button { history.toggle() } label: {
                            HStack {
                                DisclosureMark(open: history)
                                SectionTitle("History")
                                Spacer()
                            }.contentShape(Rectangle())
                        }.buttonStyle(.plain).help("Last 20 edits for this frame in this session")
                        if history {
                            ForEach(steps.indices, id: \.self) { i in
                                Button {
                                    lib.commit(photo, steps[i])
                                } label: {
                                    HStack {
                                        Text("Step \(steps.count - i)")
                                        Spacer()
                                        Text(steps[i].exposure, format: .number.precision(.fractionLength(2)))
                                        Text("EV")
                                    }.font(.system(size: Style.small)).monospacedDigit()
                                }.buttonStyle(SidebarRowStyle())
                            }
                        }
                        }
                    }
                }
                SidebarSection {
                    SectionTitle("Library").padding(.bottom, 2)
                    review("Review new photos", count: lib.newPhotos.count, action: lib.reviewNewPhotos)
                    review("Possible moves", count: lib.possibleMoves.count, action: lib.reviewMoves)
                    row(.all, "square.grid.2x2")
                    row(.picks, "flag")
                    row(.rejects, "xmark.circle")
                    row(.duplicates, "square.on.square")
                    if lib.unavailableCount > 0 || lib.scope == .unavailable {
                        row(.unavailable, "exclamationmark.triangle")
                    }
                    Button { lib.sheet = .statistics } label: {
                        HStack { Image(systemName: "chart.bar").frame(width: 18); Text("Shooting statistics"); Spacer(minLength: 0) }
                    }.buttonStyle(SidebarRowStyle())
                }
                SidebarSection { FolderPanel(lib: lib) }
                SidebarSection {
                HStack {
                    SectionTitle("Collections")
                    Spacer()
                    Button { addingToCollection = true } label: { Image(systemName: "plus") }
                        .buttonStyle(ToolButtonStyle(width: 22, height: 20)).disabled(lib.current == nil).help("Add selection to collection")
                        .popover(isPresented: $addingToCollection) {
                            VStack(alignment: .leading, spacing: 0) {
                                Button("New from selection…") {
                                    addingToCollection = false
                                    lib.sheet = .album
                                }
                                if !lib.albums.isEmpty {
                                    Divider()
                                    ScrollView {
                                        LazyVStack(spacing: 0) {
                                            ForEach(lib.albums, id: \.self) { name in
                                                Button("Add to \(name)") {
                                                    addingToCollection = false
                                                    lib.change { $0.albums.insert(name) }
                                                }.lineLimit(1).truncationMode(.middle).help(name)
                                            }
                                        }
                                    }.frame(height: CGFloat(min(10, lib.albums.count)) * 24)
                                }
                            }.buttonStyle(StudioMenuRowStyle()).frame(width: 230).padding(.vertical, 4)
                        }
                }
                if lib.albums.isEmpty {
                    Text("Select photos and use + to create a collection.").font(.system(size: Style.small)).foregroundStyle(Color.quietInk)
                }
                ForEach(lib.albums, id: \.self) { name in
                    row(.album(name), "rectangle.stack")
                        .dropDestination(for: CollectionItem.self) { items, _ in
                            lib.addToCollection(name, dropped: items)
                        }
                        .contextMenu {
                            Button("Rename…") { lib.scope = .album(name); lib.sheet = .rename }
                            Button("Remove collection") { lib.replaceCollection(name, with: nil) }
                        }
                }
                }
                if !lib.trackedFolders.isEmpty { SidebarSection { TrackedFolders(lib: lib) } }
                SidebarSection { SmartCollections(lib: lib) }
                SidebarSection {
                HStack {
                    SectionTitle("Filters")
                    Spacer()
                    Button { lib.clearFilters() } label: { Text("Clear").padding(.horizontal, 6) }
                        .buttonStyle(ToolButtonStyle(width: nil, height: 20))
                }
                StudioPicker("Rating", selection: $lib.filter.stars, options: Array(0...5)) { rating in
                    if rating == 0 { return lib.filter.exact ? "Unrated" : "Any rating" }
                    return lib.filter.exact ? "\(rating) ★" : "\(rating) ★ and up"
                }
                Toggle("Exact rating", isOn: $lib.filter.exact).toggleStyle(StudioToggleStyle()).padding(.vertical, 2)
                StudioPicker("Credit", selection: $lib.filter.credit, options: [""] + lib.credits) {
                    $0.isEmpty ? "All photographers" : $0
                }
                MetadataFilters(lib: lib).padding(.top, 4)
                }
            }.padding(.vertical, 4).controlSize(.small).font(.system(size: Style.body)).foregroundStyle(Color.labelInk)
        }.clipped()
    }

    func row(_ scope: Scope, _ symbol: String) -> some View {
        let hint = scope == .unavailable
            ? "Offline, changed or unreadable originals, including virtual copies. Select photos and use File → Find Originals…"
            : scope.title
        return Button { lib.scope = scope } label: {
            HStack {
                Image(systemName: symbol).frame(width: 18)
                Text(scope.title).lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 0)
                if scope == .unavailable {
                    Text(String(lib.unavailableCount) + (lib.checkingOriginals ? "…" : ""))
                        .monospacedDigit().fixedSize()
                        .accessibilityLabel(photoCountLabel(lib.unavailableCount) + (lib.checkingOriginals ? ", checking originals" : ""))
                }
            }
        }.buttonStyle(SidebarRowStyle(selected: lib.scope == scope)).help(hint)
    }
    @ViewBuilder private func review(_ title: String, count: Int, action: @escaping () -> Void) -> some View {
        if count > 0 {
            Button(action: action) {
                HStack(spacing: 4) {
                    Text(title).lineLimit(1)
                    Spacer(minLength: 0)
                    Text(String(count)).monospacedDigit().fixedSize()
                    Image(systemName: "chevron.right").font(.system(size: 9))
                }
            }
            .buttonStyle(SidebarRowStyle(notice: true)).disabled(!lib.canUpdateOriginals || lib.scanningFolders).accessibilityLabel("\(title), \(count)")
        }
    }
}

private struct TrackedFolders: View {
    let lib: Library

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 4) {
                SectionTitle("Tracked folders")
                Spacer(minLength: 0)
                if lib.scanningFolders {
                    Button("Stop", action: lib.stopFolderScan)
                        .help("Stop scanning tracked folders").accessibilityLabel("Stop scanning tracked folders")
                } else {
                    Button(action: lib.scanFolders) {
                        Image(systemName: "arrow.clockwise").frame(width: 20, height: 20).contentShape(Rectangle())
                    }
                    .help("Rescan tracked folders").accessibilityLabel("Rescan tracked folders")
                    .disabled(!lib.canUpdateOriginals)
                }
            }
            ForEach(lib.trackedFolders, id: \.self) { url in
                let offline = lib.offlineFolders.contains(url)
                VStack(alignment: .leading, spacing: 0) {
                    HStack(spacing: 6) {
                        Image(systemName: offline ? "externaldrive.badge.xmark" : "folder").frame(width: 16)
                        Text(url.lastPathComponent).lineLimit(1).truncationMode(.middle)
                        Spacer(minLength: 0)
                        if offline { Text("Offline").foregroundStyle(Color.warning).font(.system(size: Style.small)).fixedSize() }
                    }
                    .frame(height: 22).accessibilityElement(children: .ignore)
                    .accessibilityLabel(offline ? "Offline folder, " + url.path : url.path)
                    if offline {
                        Button("Locate Folder…") { lib.locateFolder(url) }
                            .font(.system(size: Style.small)).padding(.leading, 22).frame(height: 19)
                            .accessibilityLabel("Locate folder, " + url.path)
                            .disabled(!lib.canUpdateOriginals || lib.scanningFolders)
                    }
                }
                .padding(.horizontal, 5).contentShape(Rectangle()).help(url.path)
                .contextMenu {
                    Button("Locate Folder…") { lib.locateFolder(url) }
                        .disabled(!lib.canUpdateOriginals || lib.scanningFolders)
                    Button("Rescan Tracked Folders", action: lib.scanFolders)
                        .disabled(!lib.canUpdateOriginals || lib.scanningFolders)
                    Button("Stop Tracking") { lib.stopTracking(url) }
                        .disabled(!lib.canUpdateOriginals)
                }
            }
            if lib.scanningFolders {
                Text("Scanning folders…").font(.system(size: Style.small)).foregroundStyle(Color.quietInk)
            }
        }.buttonStyle(.plain).font(.system(size: 12))
    }
}

extension Library {
    func chooseTrackedFolder() {
        guard canUpdateOriginals, !scanningFolders else { return }
        let panel = NSOpenPanel()
        panel.title = "Track Folder"
        panel.prompt = "Track"
        panel.message = "Choose a local folder. Review new photos and possible moves before updating the catalogue."
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = false
        if panel.runModal() == .OK, let url = panel.url { trackFolder(url) }
    }
}

private struct InspectorLayoutKey: EnvironmentKey {
    static let defaultValue = WorkspaceLayout.Inspector(size: .zero, cropping: false)
}

extension EnvironmentValues {
    var inspectorLayout: WorkspaceLayout.Inspector {
        get { self[InspectorLayoutKey.self] }
        set { self[InspectorLayoutKey.self] = newValue }
    }
}

struct Inspector: View {
    @ViewState private var panelWidth: CGFloat = 0
    @Bindable var lib: Library
    let photo: Photo

    private var edits: Edits { lib.previewPhoto(photo).edits }
    private var displayed: Photo {
        var item = lib.cropPreview(photo)
        if lib.develop && lib.before { item.edits = Edits() }
        return item
    }

    var body: some View {
        GeometryReader { geometry in
            inspector(size: geometry.size)
        }.clipped()
    }

    private func inspector(size: CGSize) -> some View {
        let layout = WorkspaceLayout.Inspector(size: size, cropping: lib.cropTool, panelWidth: panelWidth)
        return VStack(spacing: 0) {
            histogram(layout)
            if lib.develop {
                PanelRule()
                HStack(spacing: 0) {
                    tool("slider.horizontal.3", "Edit", !lib.cropTool && !lib.sampling) {
                        lib.endTools()
                    }
                    tool("crop", "Crop (R)", lib.cropTool) { lib.send(.crop) }
                    tool("eyedropper", "White balance (W)", lib.sampling) { lib.send(.balance) }
                    tool("exclamationmark.triangle", "Clipping (J)", lib.clipping) { lib.send(.clipping) }
                    tool("eye", "Original", lib.before) { lib.send(.before) }
                }
                .padding(.horizontal, 12).frame(height: layout.toolbox)
                if lib.cropTool { crop }
            }
            PanelRule()
            ScrollView {
                VStack(alignment: .leading, spacing: Style.current.sheetGap) {
                if lib.develop { adjustments(layout) }
                PanelSection { SectionHeader(title: "Metadata") } content: {
                VStack(alignment: .leading, spacing: 6) {
                    detail("Camera", photo.camera)
                    detail("Body serial", photo.exif?.serial ?? "")
                    detail("Lens", photo.lens)
                    HStack(spacing: 6) {
                        field("Capture")
                        Button { lib.sheet = .time } label: {
                            HStack(spacing: 4) {
                                Text(photo.displayCapture.isEmpty ? "Adjust time…" : photo.displayCapture)
                                    .monospacedDigit().lineLimit(1).allowsTightening(true)
                                    .foregroundStyle(photo.displayCapture == photo.capture ? Color.primary : .selectionInk)
                                Image(systemName: "clock.arrow.circlepath")
                            }
                        }
                        .help(photo.capture.isEmpty ? "Adjust time for selection" : "Adjust time for selection. Original \(photo.capture)")
                    }
                    detail("Original", "\(photo.width) × \(photo.height)   \(photo.format)")
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        field("Credit")
                        Button { lib.sheet = .credit } label: {
                            HStack {
                                Text(photo.photographer.isEmpty ? "Set photographer" : photo.photographer)
                                    .lineLimit(1).truncationMode(.middle)
                                Image(systemName: "pencil")
                            }
                        }.help(photo.photographer.isEmpty ? "Edit photographer for selection" : "Edit photographer · \(photo.photographer)")
                    }
                    let folder = photo.url.deletingLastPathComponent().path
                    HStack(spacing: 6) {
                        field("Folder")
                        Text(folder).lineLimit(1).truncationMode(.middle).help(folder).textSelection(.enabled)
                    }
                }.padding(.horizontal, layout.panelInset).padding(.top, Style.current.sections == .strips ? 6 : 0).padding(.bottom, 10)
                }
                .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { panelWidth = $0 }
                PanelSection { SectionHeader(title: "Analysis") } content: {
                VStack(alignment: .leading, spacing: 6) {
                    detail("Sharpness", photo.focus.formatted(.number.precision(.fractionLength(1))))
                        .help("Estimated from edge contrast. Compare similar scenes at the same scale.")
                    detail("Subjects", photo.tags.joined(separator: ", "))
                    if lib.isDuplicate(photo) {
                        Label("Identical file in library", systemImage: "square.on.square").foregroundStyle(Color.selectionInk)
                    }
                }.padding(.horizontal, layout.panelInset).padding(.top, Style.current.sections == .strips ? 6 : 0).padding(.bottom, 10)
                }
                }
                .padding(.leading, layout.leading).padding(.trailing, layout.trailing).padding(.vertical, Style.current.sheetGap)
            }
            if lib.develop {
                PanelRule()
                HStack(spacing: 5) {
                    if lib.selected.count > 1 {
                        Button {
                            if NSApp.currentEvent?.modifierFlags.contains(.command) == true {
                                lib.autoSync.toggle()
                            } else {
                                lib.beginSettings(.syncSettings)
                            }
                        } label: { Text("Sync…").frame(maxWidth: .infinity) }
                        .help("Sync selected settings (⇧⌘S). Command-click to toggle Auto Sync.")
                        Toggle("Auto Sync", isOn: $lib.autoSync)
                            .fixedSize().padding(.horizontal, 6).frame(height: 26)
                            .help("Apply each adjustment to all selected photos (⌥⇧⌘A to enable)")
                    } else {
                        let previous = lib.previousPhoto
                        Button { lib.applyPrevious() } label: { Text("Previous").frame(maxWidth: .infinity) }
                            .disabled(previous == nil)
                            .help(previous.map { "Apply all settings from \($0.name), including crop (⌥⌘V)" } ?? "View another photo in Develop first")
                    }
                    Button { lib.commit(photo, Edits(), reset: true) } label: {
                        Text("Reset").frame(maxWidth: .infinity)
                    }.disabled(edits == Edits())
                }
                .buttonStyle(PanelActionStyle()).padding(.horizontal, 10).frame(height: layout.footer)
            }
        }
        .font(.system(size: Style.body)).controlSize(.small).buttonStyle(.plain)
        .toggleStyle(StudioToggleStyle())
        .environment(\.inspectorLayout, layout)
        .foregroundStyle(Color.ink).background(Color.panel)
        .onChange(of: photo.id) { lib.draft = nil }
        .onDisappear { lib.draft = nil }
    }

    @ViewState private var histogramOpen = true

    private func histogram(_ layout: WorkspaceLayout.Inspector) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: 5) {
                Button { NSWorkspace.shared.activateFileViewerSelecting([photo.url]) } label: {
                    Image(systemName: "folder")
                }.buttonStyle(ToolButtonStyle(width: 26, height: 22)).padding(.leading, -5).help("Show original in Finder")
                Button { histogramOpen.toggle() } label: {
                    HStack(spacing: 9) {
                        Spacer()
                        SectionTitle("Histogram")
                        DisclosureMark(open: histogramOpen)
                    }.contentShape(Rectangle())
                }
            }.frame(height: 30)
            if histogramOpen {
                Histogram(lib: lib, photo: displayed).frame(height: layout.histogram).clipShape(RoundedRectangle(cornerRadius: Style.current.radius))
                // Keep the same slider under the pointer when the next frame lacks EXIF.
                Text(photo.settings).lineLimit(1).allowsTightening(true).monospacedDigit().foregroundStyle(Color.labelInk).frame(height: 22)
                    .accessibilityHidden(photo.settings.isEmpty).help(photo.settings)
            }
            if !lib.develop { rating.padding(.top, 6) }
        }.padding(.leading, layout.leading).padding(.trailing, layout.trailing).padding(.bottom, 6)
    }

    private func tool(_ icon: String, _ title: String, _ active: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon).font(.system(size: 15))
        }.buttonStyle(ToolButtonStyle(active: active, width: 40, height: 27)).frame(maxWidth: .infinity).help(title).accessibilityLabel(title)
    }

    private var rating: some View {
        HStack(spacing: 5) {
            ForEach(1...5, id: \.self) { star in
                Button {
                    lib.mark { $0.rating = photo.rating == star ? 0 : star }
                } label: {
                    Image(systemName: star <= photo.rating ? "star.fill" : "star")
                        .foregroundStyle(star <= photo.rating ? Color.ink : .quietInk)
                }
                .accessibilityLabel("Rate \(star) stars")
            }
            Spacer()
            Button { lib.mark { $0.flag = photo.flag == .pick ? .none : .pick } } label: {
                Image(systemName: photo.flag == .pick ? "flag.fill" : "flag")
                    .foregroundStyle(photo.flag == .pick ? Color.ink : .quietInk)
            }.help("Pick (P)")
            Button { lib.mark { $0.flag = photo.flag == .reject ? .none : .reject } } label: {
                Image(systemName: photo.flag == .reject ? "xmark.circle.fill" : "xmark.circle")
                    .foregroundStyle(photo.flag == .reject ? Color.danger : .quietInk)
            }.help("Reject (X)")
        }.font(.system(size: 13)).frame(height: 19)
    }

    private func adjustments(_ layout: WorkspaceLayout.Inspector) -> some View {
        VStack(spacing: Style.current.sheetGap) {
            section("Basic", open: true) { basic(inset: layout.panelInset) }
            section("Tone Curve") {
                CurvePanel(value: staged(\.curves, CurveEdits()), lib: lib, photo: displayed)
            }
            let monochrome = edits.profile == .mono
            section(monochrome ? EditGroup.grayMixer.title : EditGroup.mixer.title) {
                MixerPanel(value: colourEdits, monochrome: monochrome)
            }
            section("Colour Grading") { GradingPanel(value: colourEdits) }
            section("Detail") {
                DetailPanel(value: staged(\.finishing, FinishingEdits()), lib: lib, photo: displayed)
            }
            section("Lens Corrections") {
                LensPanel(value: staged(\.finishing, FinishingEdits()), lens: setting(\.lens), photo: photo)
            }
            section("Transform") { TransformPanel(value: staged(\.finishing, FinishingEdits())) }
            section("Effects") { EffectsPanel(value: staged(\.finishing, FinishingEdits())) }
            section("Calibration") { CalibrationPanel(value: colourEdits) }
        }
        .environment(\.finishEdit, { if let draft = lib.draft, draft.id == photo.id { commit(draft.edits) } })
    }

    private func section<Content: View>(_ label: String, open: Bool = false, @ViewBuilder content: @escaping () -> Content) -> some View {
        Fold(title: label, initiallyOpen: open, lib: lib, photo: photo) {
            content().adjustmentGroup(label)
        }
    }

    private func basic(inset: CGFloat) -> some View {
        let values = staged(\.basic, BasicEdits())
        let rainbow = Color.railRainbow
        let rule = PanelRule().padding(.horizontal, Style.current.sections == .strips ? -inset : 0)
        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 5) {
                Spacer()
                Button("Auto") { lib.autoAdjust(photo, whiteBalance: false) }.buttonStyle(StudioButtonStyle(height: 20))
                Button { lib.monochrome() } label: { Text("B&W").padding(.horizontal, 9) }
                    .buttonStyle(ToolButtonStyle(active: values.wrappedValue.profile == .mono, width: nil, height: 20))
            }.frame(height: 26)
            HStack(spacing: 18) {
                Text("Profile").foregroundStyle(Color.labelInk)
                StudioPicker("Profile", selection: setting(\.profile), options: Profile.allCases, inline: .leading) { $0.rawValue }
            }.frame(height: 40)
            rule
            HStack(spacing: 7) {
                Button {
                    lib.before = false
                    lib.send(.balance)
                } label: {
                    Image(systemName: "eyedropper").font(.system(size: 18, weight: .light))
                }.buttonStyle(ToolButtonStyle(active: lib.sampling, width: 31, height: 29)).padding(.leading, -5).padding(.trailing, 5).help("Pick a neutral area (W)")
                Text("WB").foregroundStyle(Color.labelInk).frame(width: 48, alignment: .trailing)
                StudioPicker("White balance", selection: whiteBalance,
                             options: ["As Shot", "Auto", "Daylight", "Cloudy", "Tungsten"], inline: .trailing) { $0 }
                    .padding(.trailing, 28)
            }.frame(height: 36)
            DevelopSlider("Temp", value: stage(\.temperature), range: 2000...10000, neutral: 6500, colors: Color.railTemperature)
            DevelopSlider("Tint", value: stage(\.tintAmount), range: -150...150, colors: Color.railTint)
            rule.padding(.top, 4)
            groupTitle("Tone", .tone)
            DevelopSlider("Exposure", value: stage(\.exposure), range: -5...5, digits: 2)
            DevelopSlider("Contrast", value: stage(\.contrastAmount))
            PanelRule(soft: true).padding(.vertical, 3)
            DevelopSlider("Highlights", value: values.highlights)
            DevelopSlider("Shadows", value: values.shadows)
            DevelopSlider("Whites", value: values.whites)
            DevelopSlider("Blacks", value: values.blacks)
            rule.padding(.top, 4)
            groupTitle("Presence", .presence)
            DevelopSlider("Texture", value: values.texture)
            DevelopSlider("Clarity", value: values.clarity)
            DevelopSlider("Dehaze", value: values.dehaze)
            if values.wrappedValue.profile != .mono {
                PanelRule(soft: true).padding(.vertical, 5)
                DevelopSlider("Vibrance", value: stage(\.vibranceAmount), colors: rainbow)
                DevelopSlider("Saturation", value: stage(\.saturationAmount), colors: rainbow)
            }
        }
        .environment(\.basicWidth, max(1, panelWidth - 2 * inset))
    }

    private func groupTitle(_ title: String, _ group: BasicGroup) -> some View {
        let action = "Reset " + title
        let row = SliderScale.row
        return Group {
            if #available(macOS 15, *) {
                Text(title).modifierKeyAlternate(.option) { Text(action).foregroundStyle(Color.signal) }
            } else {
                Text(title)
            }
        }
        .font(.system(size: Style.body, weight: .medium)).foregroundStyle(Color.ink)
        .padding(.top, 8).padding(.bottom, 2)
        .contentShape(Rectangle())
        .gesture(TapGesture().modifiers(.option).onEnded { reset(group) })
        .accessibilityAddTraits(.isHeader)
        .accessibilityAction(named: Text(action)) { reset(group) }
        .help("Option-click to reset \(title)")
        .padding(.leading, row.label_width + row.gap)
    }

    private func reset(_ group: BasicGroup) {
        if WorkspaceKeys.finishEntry() { lib.resetBasic(group) }
    }

    private var whiteBalance: Binding<String> {
        Binding(get: {
            guard let current = lib.active else { return "As Shot" }
            let currentEdits = lib.previewPhoto(current).edits
            guard currentEdits.tintAmount == 0 else { return "Custom" }
            switch currentEdits.warmth {
            case 0: return "As Shot"
            case -1000: return "Daylight"
            case 500: return "Cloudy"
            case -3300: return "Tungsten"
            default: return "Custom"
            }
        }, set: { choice in
            guard let current = lib.active else { return }
            switch choice {
            case "As Shot": lib.setBalance(current, warmth: 0, tint: 0)
            case "Auto": lib.autoAdjust(current, whiteBalance: true)
            case "Daylight": lib.setBalance(current, warmth: -1000, tint: 0)
            case "Cloudy": lib.setBalance(current, warmth: 500, tint: 0)
            case "Tungsten": lib.setBalance(current, warmth: -3300, tint: 0)
            default: break
            }
        })
    }

    private var crop: some View {
        VStack(spacing: 2) {
            HStack(spacing: 6) {
                Text("Aspect").foregroundStyle(Color.labelInk)
                StudioPicker("Crop aspect", selection: $lib.cropEdits.nativeCrop, options: Crop.allCases.map(Optional.some)) {
                    $0?.rawValue ?? "Replace crop…"
                }
                cropButton("arrow.left.arrow.right", "Swap aspect (X)") { lib.swapCropAspect() }
                    .disabled(!lib.canSwapCropAspect)
            }
            if let framing = lib.cropEdits.framing {
                HStack(spacing: 5) {
                    Text("Imported crop")
                    if framing.angle != 0 {
                        Text(String(format: "%+.2f°", framing.angle)).monospacedDigit()
                    }
                    Spacer(minLength: 0)
                    Button("Reset crop") { lib.cropEdits.nativeCrop = .original }
                        .buttonStyle(StudioButtonStyle()).help("Remove imported crop and straightening")
                }.lineLimit(1).padding(.top, 3)
            } else if lib.cropEdits.crop != .original {
                DevelopSlider("Horizontal", value: $lib.cropEdits.centerX, range: 0...1, neutral: 0.5, digits: 2)
                DevelopSlider("Vertical", value: $lib.cropEdits.centerY, range: 0...1, neutral: 0.5, digits: 2)
            }
            HStack(spacing: 6) {
                cropButton("rotate.left", "Rotate left") { rotate(3) }
                cropButton("rotate.right", "Rotate right") { rotate(1) }
                Spacer(minLength: 0)
                Button("Cancel") { lib.cancelCrop() }.help("Cancel crop (Esc)")
                Button("Done") { lib.acceptCrop() }.buttonStyle(StudioButtonStyle(primary: true))
                    .help("Apply crop (Return)")
            }
            .buttonStyle(StudioButtonStyle()).padding(.top, 3)
        }
        .padding(.horizontal, 10).padding(.vertical, 5)
        .adjustmentGroup("Crop")
    }

    private func cropButton(_ icon: String, _ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon).font(.system(size: 13))
        }
        .buttonStyle(ToolButtonStyle(width: 24)).help(title).accessibilityLabel(title)
    }

    var colourEdits: Binding<ColourEdits> { staged(\.colour, ColourEdits()) }

    private func stage<T>(_ key: WritableKeyPath<Edits, T>) -> Binding<T> {
        // A keyboard adjustment can outlive this view's photo or its latest render.
        Binding(get: { [lib] in
            guard let current = lib.active else { return Edits()[keyPath: key] }
            return lib.previewPhoto(current).edits[keyPath: key]
        }, set: { [lib] value in
            guard let current = lib.active else { return }
            var staged = lib.previewPhoto(current)
            staged.edits[keyPath: key] = value
            lib.draft = staged
            lib.before = false
        })
    }

    private func staged<T: Equatable>(_ key: WritableKeyPath<Edits, T?>, _ neutral: T) -> Binding<T> {
        let binding = stage(key)
        return Binding(get: { binding.wrappedValue ?? neutral }, set: { binding.wrappedValue = $0 == neutral ? nil : $0 })
    }

    private func field(_ title: String) -> some View {
        Text(title).foregroundStyle(Color.quietInk).frame(width: 64, alignment: .leading)
    }

    @ViewBuilder private func detail(_ title: String, _ value: String) -> some View {
        if !value.isEmpty {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                field(title)
                Text(value).monospacedDigit().textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func setting<Value>(_ key: WritableKeyPath<Edits, Value>) -> Binding<Value> {
        Binding(get: { [lib] in
            guard let current = lib.active else { return Edits()[keyPath: key] }
            return lib.previewPhoto(current).edits[keyPath: key]
        }, set: { [lib] value in
            guard let current = lib.active else { return }
            var updated = lib.previewPhoto(current).edits
            updated[keyPath: key] = value
            lib.commit(current, updated)
        })
    }

    private func rotate(_ turns: Int) {
        lib.cropEdits.turns = (lib.cropEdits.turns + turns) % 4
    }

    private func commit(_ updated: Edits) {
        lib.draft = nil
        lib.before = false
        guard updated != photo.edits else { return }
        lib.commit(photo, updated)
    }
}

private extension Edits {
    // Imported framing is shown until an explicit aspect choice replaces it.
    var nativeCrop: Crop? {
        get { framing == nil ? crop : nil }
        set {
            guard let newValue else { return }
            if framing != nil || newValue == .original {
                centerX = 0.5
                centerY = 0.5
            }
            framing = nil
            crop = newValue
        }
    }

    var profile: Profile {
        get { basic?.profile ?? .standard }
        set {
            var settings = basic ?? BasicEdits()
            settings.profile = newValue
            basic = settings == BasicEdits() ? nil : settings
        }
    }

    var tintAmount: Double {
        get { tint ?? 0 }
        set { tint = newValue == 0 ? nil : newValue }
    }

    var vibranceAmount: Double {
        get { (vibrance ?? 0) * 100 }
        set { vibrance = newValue == 0 ? nil : newValue / 100 }
    }
    var temperature: Double {
        get { warmth + 6500 }
        set { warmth = newValue - 6500 }
    }
    var contrastAmount: Double {
        get { (contrast - 1) * 200 }
        set { contrast = 1 + newValue / 200 }
    }
    var saturationAmount: Double {
        get { (saturation - 1) * 100 }
        set { saturation = 1 + newValue / 100 }
    }
}

/// Groups are told apart by space first. Only the firm break draws a line.
struct PanelRule: View {
    var soft = false
    var body: some View {
        if soft { Color.clear.frame(height: 1) } else { Hairline() }
    }
}

struct PanelTitle: View {
    let title: String
    init(_ title: String) { self.title = title }
    var body: some View {
        Text(title).foregroundStyle(Color.ink).font(.system(size: Style.body, weight: .medium))
            .padding(.leading, 67).padding(.top, 9).padding(.bottom, 4)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct DisclosureMark: View {
    let open: Bool
    var body: some View {
        Image(systemName: open ? "chevron.down" : "chevron.left")
            .font(.system(size: 9, weight: .bold)).foregroundStyle(Color.quietInk).frame(width: 12)
    }
}

/// Title on the right, where Lightroom users look for it.
struct SectionHeader: View {
    let title: String
    var edited = false
    var hovering = false
    var open: Bool?

    var body: some View {
        HStack(spacing: 7) {
            Spacer(minLength: 0)
            if edited {
                Circle().fill(Color.signal).frame(width: 5, height: 5).accessibilityLabel("Edited")
            }
            Text(title).font(.system(size: Style.heading, weight: .medium))
                .foregroundStyle(hovering ? .white : open == false ? Color.labelInk : .ink).lineLimit(1)
            if let open { DisclosureMark(open: open) }
        }
        .padding(.trailing, open == nil ? 12 : 8).frame(height: Style.current.headerHeight).contentShape(Rectangle())
    }
}

/// One panel in the right column, as an open list, a strip or a separate sheet.
struct PanelSection<Header: View, Content: View>: View {
    @Environment(\.inspectorLayout) private var layout
    @ViewBuilder let header: Header
    @ViewBuilder let content: Content

    var body: some View {
        let style = Style.current
        let bleed = EdgeInsets(top: 0, leading: -layout.leading, bottom: 0, trailing: -layout.trailing)
        VStack(spacing: 0) {
            header.background { if style.sections == .strips { style.control.padding(bleed) } }
            content.frame(maxWidth: .infinity, alignment: .leading)
        }
        .background {
            switch style.sections {
            case .open: Color.clear
            case .strips: style.sheet.padding(bleed)
            case .sheets: RoundedRectangle(cornerRadius: style.sheetRadius).fill(style.sheet)
            }
        }
        .overlay(alignment: .bottom) { if style.sections != .sheets { Hairline().padding(bleed) } }
    }
}

struct SidebarRowStyle: ButtonStyle {
    var selected = false
    var notice = false
    @Environment(\.isEnabled) private var enabled
    @ViewState private var hovering = false

    func makeBody(configuration: Configuration) -> some View {
        SidebarRowBody(look: ControlLook(hovering: hovering, pressed: configuration.isPressed, enabled: enabled, active: selected),
                       notice: notice) { configuration.label }
            .onHover { hovering = $0 }
            .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

struct SidebarRowBody<Label: View>: View {
    let look: ControlLook
    var notice = false
    @ViewBuilder let label: Label

    var body: some View {
        let style = Style.current
        label
            .foregroundStyle(!look.enabled ? style.disabled : look.active || look.hovering ? style.ink : style.label)
            .padding(.horizontal, 6).frame(maxWidth: .infinity, alignment: .leading).frame(height: 23)
            .chip(look.active ? style.selected : look.pressed ? style.pressed : look.hovering && look.enabled || notice ? style.hover.opacity(0.55) : .clear)
            .controlOutline(look.focused && look.enabled ? style.accent : .clear, width: 2)
            .overlay(alignment: .leading) {
                if look.active, style.tabs != .fill { Rectangle().fill(style.accent).frame(width: 2).padding(.vertical, 5) }
            }
            .contentShape(Rectangle())
    }
}

private struct Fold<Content: View>: View {
    @Environment(\.inspectorLayout) private var layout
    let title: String
    let lib: Library
    let photo: Photo
    @ViewState private var open: Bool
    @GestureState private var peeking = false
    @ViewState private var hovering = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let content: () -> Content

    init(title: String, initiallyOpen: Bool, lib: Library, photo: Photo, @ViewBuilder content: @escaping () -> Content) {
        self.title = title
        self.lib = lib
        self.photo = photo
        self.content = content
        _open = State(initialValue: initiallyOpen)
    }

    private var edited: Bool {
        if title == "Lens Corrections" {
            let finish = lib.previewPhoto(photo).edits.finishing
            return !lib.previewPhoto(photo).edits.lens && photo.correctable || (finish?.distortion ?? 0) != 0 || (finish?.lensAmount ?? 0) != 0
        }
        let edits = lib.previewPhoto(photo).edits
        return without(edits) != edits
    }

    var body: some View {
        PanelSection {
            HStack(spacing: 0) {
                Image(systemName: peeking ? "eye.slash.fill" : "eye.fill")
                    .font(.system(size: 11)).foregroundStyle(peeking ? Color.signal : edited ? .labelInk : .disabledInk)
                    .frame(width: 22, height: 24).padding(.leading, 4)
                    .contentShape(Rectangle())
                    .gesture(DragGesture(minimumDistance: 0).updating($peeking) { _, pressed, _ in pressed = true })
                    .help("Hold to preview without \(title)")
                    .onChange(of: peeking) {
                        if peeking && lib.draft == nil && !lib.before {
                            var preview = photo
                            preview.edits = without(photo.edits)
                            lib.draft = preview
                        } else if !peeking && lib.draft?.id == photo.id && lib.draft?.edits == without(photo.edits) {
                            lib.draft = nil
                        }
                    }
                Button {
                    // The panel below moves, so show where it went.
                    withAnimation(reduceMotion ? nil : .easeOut(duration: 0.14)) { open.toggle() }
                } label: {
                    SectionHeader(title: title, edited: edited, hovering: hovering, open: open)
                }.buttonStyle(.plain).onHover { hovering = $0 }
                    .accessibilityValue(open ? "Expanded" : "Collapsed")
            }
        } content: {
            if open {
                content().padding(.horizontal, layout.panelInset).padding(.top, Style.current.sections == .strips ? 6 : 0).padding(.bottom, 10)
            }
        }
    }

    private func without(_ current: Edits) -> Edits {
        var edits = current
        switch title {
        case "Basic":
            edits.basic = nil
            edits.exposure = 0
            edits.warmth = 0
            edits.tint = nil
            edits.contrast = 1
            edits.vibrance = nil
            edits.saturation = 1
        case "Tone Curve": edits.curves = nil
        case EditGroup.mixer.title: edits.apply(Edits(), groups: [.mixer])
        case EditGroup.grayMixer.title: edits.apply(Edits(), groups: [.grayMixer])
        case "Colour Grading": edits.colour?.grading = [:]
        case "Calibration":
            edits.colour?.primaries = [:]
            edits.colour?.shadowTint = 0
        case "Detail":
            edits.finishing?.sharpen = 0
            edits.finishing?.luminance = 0
            edits.finishing?.chroma = 0
        case "Lens Corrections":
            edits.lens = false
            edits.finishing?.distortion = 0
            edits.finishing?.lensAmount = 0
        case "Transform":
            edits.finishing?.vertical = 0
            edits.finishing?.horizontal = 0
            edits.finishing?.rotation = 0
            edits.finishing?.aspect = 0
            edits.finishing?.scale = 100
            edits.finishing?.offsetX = 0
            edits.finishing?.offsetY = 0
        case "Effects":
            edits.finishing?.amount = 0
            edits.finishing?.grain = 0
        default: break
        }
        return edits
    }
}
