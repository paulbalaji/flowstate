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
            VStack(alignment: .leading, spacing: 0) {
                StudioField("Name, tag, lens or date", text: $lib.filter.search)
                    .accessibilityLabel("Search photos").help("Search names, tags, collections, cameras, lenses, dates and photographers")
                    .padding(.horizontal, 10).padding(.vertical, 4)
                if lib.develop {
                    SidebarSection { PresetPanel(lib: lib) }
                    if let photo = lib.active, let steps = lib.history[photo.id], !steps.isEmpty {
                        SidebarSection {
                        Button { history.toggle() } label: {
                            HStack {
                                SectionTitle("History")
                                Spacer()
                                DisclosureMark(open: history)
                            }.contentShape(Rectangle())
                        }.buttonStyle(BareButtonStyle()).help("Last 20 edits for this frame in this session")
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
                    SectionTitle("Library").frame(height: 22)
                    review("Review new photos", count: lib.newPhotos.count, action: lib.reviewNewPhotos)
                    review("Possible moves", count: lib.possibleMoves.count, action: lib.reviewMoves)
                    row(.all)
                    row(.picks)
                    row(.rejects)
                    row(.duplicates)
                    if lib.unavailableCount > 0 || lib.scope == .unavailable {
                        row(.unavailable)
                    }
                    // A report about the photos in view, not another set of photos.
                    Button { lib.sheet = .statistics } label: {
                        Text("Shooting statistics…")
                    }.buttonStyle(SidebarRowStyle()).padding(.top, 9).help("Keeper rate by camera, lens or exposure for the photos in view")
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
                    Text("Select photos, then add them with +.").font(.system(size: Style.small)).foregroundStyle(Color.quietInk)
                }
                ForEach(lib.albums, id: \.self) { name in
                    row(.album(name))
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
            }.padding(.vertical, 4).controlSize(.small).font(.system(size: Style.body)).foregroundStyle(Color.quietInk)
        }.clipped()
    }

    func row(_ scope: Scope) -> some View {
        let hint = scope == .unavailable
            ? "Offline, changed or unreadable originals, including virtual copies. Select photos and use File → Find Originals…"
            : scope.title
        return Button { lib.scope = scope } label: {
            HStack {
                if scope == .unavailable { Image(systemName: "exclamationmark.triangle").foregroundStyle(Color.warning) }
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
        }.buttonStyle(BareButtonStyle()).font(.system(size: 12))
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
                // A band of its own between what the camera did and what you do. Healing and masks join here.
                Hairline()
                HStack(spacing: 14) {
                    tool(.adjust, !lib.cropTool, "Edit", "Edit") { lib.endTools() }
                    tool(.crop, lib.cropTool, "Crop", "Crop and rotate (R)") { lib.send(.crop) }
                    Spacer(minLength: 0)
                }
                .padding(.leading, layout.leading + layout.panelInset + Style.axis - 7).frame(height: layout.toolbox)
                if lib.cropTool { crop.padding(.leading, layout.leading).padding(.trailing, layout.trailing) }
            }
            Hairline()
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                if lib.develop { adjustments(layout) }
                PanelSection { SectionHeader(title: "Metadata") } content: {
                VStack(alignment: .leading, spacing: 6) {
                    detail("Camera", photo.camera)
                    detail("Serial", photo.exif?.serial ?? "")
                    detail("Lens", photo.lens)
                    HStack(spacing: 7) {
                        field("Taken")
                        Button { lib.sheet = .time } label: {
                            Text(photo.displayCapture.isEmpty ? "Set time…" : CaptureLabel.text(photo.displayCapture))
                                .font(.figures(Style.body)).lineLimit(1).allowsTightening(true)
                        }.buttonStyle(ValueButtonStyle(edited: photo.displayCapture != photo.capture))
                        .help(photo.capture.isEmpty ? "Adjust time for selection" : "Adjust time for selection. Original \(photo.capture)")
                    }
                    detail("Size", "\(photo.width) × \(photo.height) \(photo.format)")
                    HStack(spacing: 7) {
                        field("Credit")
                        Button { lib.sheet = .credit } label: {
                            Text(photo.photographer.isEmpty ? "Set photographer…" : photo.photographer)
                                .lineLimit(1).truncationMode(.middle)
                        }.buttonStyle(ValueButtonStyle()).help(photo.photographer.isEmpty ? "Edit photographer for selection" : "Edit photographer · \(photo.photographer)")
                    }
                    let folder = photo.url.deletingLastPathComponent().path
                    HStack(spacing: 7) {
                        field("Folder")
                        Button { NSWorkspace.shared.activateFileViewerSelecting([photo.url]) } label: {
                            Text(folder).lineLimit(1).truncationMode(.middle)
                        }.buttonStyle(ValueButtonStyle()).help(folder + "\nShow the original in Finder")
                    }
                }.padding(.horizontal, layout.panelInset).padding(.bottom, 14)
                }
                .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { panelWidth = $0 }
                PanelSection { SectionHeader(title: "Analysis") } content: {
                VStack(alignment: .leading, spacing: 6) {
                    detail("Sharpness", photo.focus.formatted(.number.precision(.fractionLength(0))))
                        .help("Estimated from edge contrast. Compare similar scenes at the same scale.")
                    detail("Subjects", photo.tags.joined(separator: ", "))
                    if lib.isDuplicate(photo) {
                        Label("Identical file in library", systemImage: "square.on.square").foregroundStyle(Color.ink)
                    }
                }.padding(.horizontal, layout.panelInset).padding(.bottom, 14)
                }
                }
                .padding(.leading, layout.leading).padding(.trailing, layout.trailing)
            }
            .overlay(alignment: .bottom) { if lib.develop { ScrollFade() } }
            if lib.develop {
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
        .font(.system(size: Style.body)).controlSize(.small).buttonStyle(BareButtonStyle())
        .toggleStyle(StudioToggleStyle())
        .environment(\.inspectorLayout, layout)
        .foregroundStyle(Color.ink).background(Color.panel)
        .onChange(of: photo.id) { lib.draft = nil }
        .onDisappear { lib.draft = nil }
    }

    @ViewState private var histogramOpen = true

    private func histogram(_ layout: WorkspaceLayout.Inspector) -> some View {
        // The plot needs no title. Its shooting data stays when it is folded away.
        let shot = photo.settings.components(separatedBy: "  ·  ")
        return VStack(spacing: 0) {
            if histogramOpen {
                Histogram(lib: lib, photo: displayed, warnings: lib.develop).frame(height: layout.histogram + 12)
            }
            Button { histogramOpen.toggle() } label: {
                HStack(spacing: 0) {
                    ForEach(shot, id: \.self) { part in
                        Text(part).lineLimit(1).allowsTightening(true).font(.figures(Style.body))
                        Spacer(minLength: 4)
                    }
                    DisclosureMark(open: histogramOpen)
                }.foregroundStyle(Color.quietInk).padding(.trailing, layout.panelInset).frame(height: 27).contentShape(Rectangle())
            }
            .help(histogramOpen ? "Hide the histogram" : "Show the histogram")
            .accessibilityLabel("Histogram, " + photo.settings).accessibilityValue(histogramOpen ? "Expanded" : "Collapsed")
            if !lib.develop { rating.padding(.leading, layout.panelInset + Style.axis).padding(.top, 4).padding(.bottom, 8) }
        }.padding(.leading, layout.leading).padding(.trailing, layout.trailing).padding(.top, 8)
    }

    private func tool(_ symbol: Glyph.Name, _ active: Bool, _ name: String, _ help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) { Glyph(symbol, size: 18) }
            .buttonStyle(ToolButtonStyle(active: active, width: 32, height: 26)).help(help).accessibilityLabel(name)
    }

    private var rating: some View {
        HStack(spacing: 5) {
            ForEach(1...5, id: \.self) { star in
                Button {
                    lib.mark { $0.rating = photo.rating == star ? 0 : star }
                } label: {
                    Image(systemName: star <= photo.rating ? "star.fill" : "star")
                        .foregroundStyle(star <= photo.rating ? Color.active : .restInk)
                }
                .accessibilityLabel("Rate \(star) stars")
            }
            Spacer()
            Button { lib.mark { $0.flag = photo.flag == .pick ? .none : .pick } } label: {
                Glyph(.pick, size: 15).foregroundStyle(photo.flag == .pick ? Color.active : .restInk).contentShape(Rectangle())
            }.help("Pick (P)").accessibilityLabel("Pick").accessibilityAddTraits(photo.flag == .pick ? .isSelected : [])
            Button { lib.mark { $0.flag = photo.flag == .reject ? .none : .reject } } label: {
                Glyph(.reject, size: 13).foregroundStyle(photo.flag == .reject ? Color.danger : .restInk).contentShape(Rectangle())
            }.help("Reject (X)").accessibilityLabel("Reject").accessibilityAddTraits(photo.flag == .reject ? .isSelected : [])
        }.font(.system(size: 13)).frame(height: 19)
    }

    private func adjustments(_ layout: WorkspaceLayout.Inspector) -> some View {
        VStack(spacing: 0) {
            section("Basic", open: true) { basic(inset: layout.panelInset) }
            section("Tone Curve") {
                CurvePanel(value: staged(\.curves, CurveEdits()), lib: lib, photo: displayed)
            }
            let monochrome = edits.profile.isMonochrome
            section(monochrome ? EditGroup.grayMixer.title : EditGroup.mixer.title) {
                MixerPanel(value: colourEdits, monochrome: monochrome)
            }
            section("Colour Grading") { GradingPanel(value: colourEdits) }
            section("Detail") {
                DetailPanel(value: staged(\.finishing, FinishingEdits()), lib: lib, photo: displayed)
            }
            section("Lens Corrections") {
                LensPanel(value: staged(\.finishing, FinishingEdits()), lens: setting(\.lens), photo: displayed)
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
        return VStack(alignment: .leading, spacing: 0) {
            let mono = values.wrappedValue.profile.isMonochrome
            named("Profile", edited: values.wrappedValue.profile != .standard) {
                StudioPicker("Profile", selection: setting(\.profile), options: lib.profiles(for: photo), inline: .leading,
                             edited: values.wrappedValue.profile != .standard) { $0.title }
                Button { lib.monochrome() } label: { Text("B&W").padding(.horizontal, 6) }
                    .buttonStyle(ToolButtonStyle(active: mono, word: true, width: nil, height: 20)).help("Black and white (V)")
            }
            named("WB", edited: whiteBalance.wrappedValue != "As Shot") {
                StudioPicker("White balance", selection: whiteBalance,
                             options: ["As Shot", "Auto"] + (adobe ? WhiteBalance.presets.map(\.0) : ["Daylight", "Cloudy", "Tungsten"]),
                             inline: .leading,
                             edited: whiteBalance.wrappedValue != "As Shot") { $0 }
                Button {
                    lib.before = false
                    lib.send(.balance)
                } label: {
                    Image(systemName: "eyedropper").font(.system(size: 13))
                }.buttonStyle(ToolButtonStyle(active: lib.sampling, width: 26, height: 20)).help("Click a neutral area in the photo (W)").accessibilityLabel("Pick white balance")
            }
            // Without the photo there is no As Shot number to show or to start from.
            let white = shownWhite(edits), neutral = asShot ?? white ?? WhiteBalance(6000, 0)
            let placeholder = white == nil ? "As Shot" : nil
            DevelopSlider("Temp", value: balance(\.temperature), range: 2000...10000, neutral: neutral.temperature,
                          colors: Color.railTemperature, placeholder: placeholder)
            DevelopSlider("Tint", value: balance(\.tint), range: -150...150, neutral: neutral.tint,
                          colors: Color.railTint, placeholder: placeholder)
            groupTitle("Tone", .tone)
                .overlay(alignment: .bottomTrailing) {
                    Button { lib.autoAdjust(photo, whiteBalance: false) } label: { Text("Auto").padding(.horizontal, 6) }
                        .buttonStyle(ToolButtonStyle(word: true, width: nil, height: 20)).padding(.trailing, SliderScale.row(basicWidth: panelWidth - 2 * inset).trailing - 6)
                        .help("Set tone automatically")
                }
            DevelopSlider("Exposure", value: stage(\.exposure), range: -5...5, digits: 2)
            DevelopSlider("Contrast", value: stage(\.contrastAmount))
            PanelRule(soft: true).padding(.vertical, 3)
            DevelopSlider("Highlights", value: values.highlights)
            DevelopSlider("Shadows", value: values.shadows)
            DevelopSlider("Whites", value: values.whites)
            DevelopSlider("Blacks", value: values.blacks)
            groupTitle("Presence", .presence)
            DevelopSlider("Texture", value: values.texture)
            DevelopSlider("Clarity", value: values.clarity)
            DevelopSlider("Dehaze", value: values.dehaze)
            if !values.wrappedValue.profile.isMonochrome {
                PanelRule(soft: true).padding(.vertical, 5)
                DevelopSlider("Vibrance", value: stage(\.vibranceAmount), colors: rainbow)
                DevelopSlider("Saturation", value: stage(\.saturationAmount), colors: rainbow)
            }
        }
        .environment(\.basicWidth, max(1, panelWidth - 2 * inset))
    }

    private func groupTitle(_ title: String, _ group: BasicGroup) -> some View {
        let action = "Reset " + title
        return Group {
            if #available(macOS 15, *) {
                Text(title).modifierKeyAlternate(.option) { Text(action).foregroundStyle(Color.active) }
            } else {
                Text(title)
            }
        }
        .font(.system(size: Style.body, weight: .medium)).foregroundStyle(Color.ink)
        .padding(.top, 14).padding(.bottom, 3)
        .contentShape(Rectangle())
        .gesture(TapGesture().modifiers(.option).onEnded { reset(group) })
        .accessibilityAddTraits(.isHeader)
        .accessibilityAction(named: Text(action)) { reset(group) }
        .help("Option-click to reset \(title)")
        .padding(.leading, Style.axis).frame(maxWidth: .infinity, alignment: .leading)
    }

    private func named<Content: View>(_ name: String, edited: Bool, @ViewBuilder content: () -> Content) -> some View {
        HStack(spacing: 7) {
            Text(name).foregroundStyle(edited ? Color.active : .restInk).frame(width: Style.axis - 7, alignment: .trailing)
            content()
        }.frame(height: 24)
    }

    private func reset(_ group: BasicGroup) {
        if WorkspaceKeys.finishEntry() { lib.resetBasic(group) }
    }

    private var whiteBalance: Binding<String> {
        Binding(get: {
            guard let current = lib.active else { return "As Shot" }
            let currentEdits = lib.previewPhoto(current).edits
            if adobe {
                guard let white = currentEdits.white else { return "As Shot" }
                return WhiteBalance.presets.first { $0.1 == white }?.0 ?? "Custom"
            }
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
            if adobe, choice != "Auto" {
                lib.setBalance(current, white: WhiteBalance.presets.first { $0.0 == choice }?.1)
                return
            }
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
                Text("Aspect").foregroundStyle(Color.quietInk).frame(width: Style.axis - 6, alignment: .trailing)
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
                        Text(String(format: "%+.2f°", framing.angle)).font(.figures(Style.body))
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

    // Whether Temp and Tint hold absolute values. As Shot in Kelvin is known
    // once the photo has loaded. Other profiles show 6500 and 0 for As Shot.
    private var adobe: Bool { lib.active.map { lib.previewPhoto($0).edits.profile.usesEngine } ?? false }
    private var loaded: EngineFrame? { lib.active.flatMap { lib.engineFrame(lib.previewPhoto($0)) } }
    private var asShot: WhiteBalance? { adobe ? loaded?.asShotWhite : WhiteBalance(6500, 0) }

    private func shownWhite(_ edits: Edits) -> WhiteBalance? {
        adobe ? edits.white ?? loaded?.asShotWhite : WhiteBalance(edits.temperature, edits.tintAmount)
    }

    private func balance(_ key: WritableKeyPath<WhiteBalance, Double>) -> Binding<Double> {
        let stored = stage(\.self)
        return Binding(get: { (shownWhite(stored.wrappedValue) ?? WhiteBalance(6000, 0))[keyPath: key] }, set: {
            guard var white = shownWhite(stored.wrappedValue) else { return }
            white[keyPath: key] = $0
            if adobe {
                if let loaded { stored.wrappedValue.white = loaded.stored(white) } else { stored.wrappedValue.white = white }
            } else if key == \.temperature { stored.wrappedValue.temperature = $0 } else { stored.wrappedValue.tintAmount = $0 }
        })
    }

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
        Text(title).foregroundStyle(Color.quietInk).frame(width: Style.axis - 7, alignment: .trailing)
    }

    @ViewBuilder private func detail(_ title: String, _ value: String) -> some View {
        if !value.isEmpty {
            HStack(alignment: .firstTextBaseline, spacing: 7) {
                field(title)
                Text(value).font(["Camera", "Serial", "Lens"].contains(title) ? .fileName(Style.body) : .figures(Style.body)).textSelection(.enabled)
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

/// A pause between groups. Space does the work, so nothing is drawn.
struct PanelRule: View {
    var soft = false
    var body: some View { Color.clear.frame(height: soft ? 1 : 6) }
}

struct PanelTitle: View {
    let title: String
    init(_ title: String) { self.title = title }
    var body: some View {
        Text(title).foregroundStyle(Color.ink).font(.system(size: Style.body, weight: .medium))
            .padding(.leading, Style.axis).padding(.top, 12).padding(.bottom, 3)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// Folds a panel. It sits at the right end of the heading. Folders in the tree have theirs before the name.
struct DisclosureMark: View {
    let open: Bool
    var body: some View {
        Image(systemName: open ? "chevron.down" : "chevron.left")
            .font(.system(size: 9, weight: .bold)).foregroundStyle(Color.quietInk).frame(width: 12)
    }
}

struct SectionHeader: View {
    @Environment(\.inspectorLayout) private var layout
    let title: String
    var hovering = false
    var open: Bool?

    var body: some View {
        HStack(spacing: 0) {
            Text(title).font(.system(size: Style.heading, weight: .medium))
                .foregroundStyle(hovering || open != false ? Color.ink : .restInk).lineLimit(1)
            Spacer(minLength: 4)
            if let open { DisclosureMark(open: open) }
        }
        .padding(.leading, layout.panelInset + Style.axis).padding(.trailing, layout.panelInset)
        .frame(height: Style.headerHeight).contentShape(Rectangle())
    }
}

/// One panel in the right column.
struct PanelSection<Header: View, Content: View>: View {
    @ViewBuilder let header: Header
    @ViewBuilder let content: Content

    var body: some View {
        VStack(spacing: 0) {
            header
            content.frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

/// A value that opens an editor. It looks like the values around it until the pointer finds it.
struct ValueButtonStyle: ButtonStyle {
    var edited = false
    @Environment(\.isFocused) private var focused
    @ViewState private var hovering = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label.foregroundStyle(edited ? Color.active : .ink)
            .padding(.horizontal, 5).padding(.vertical, 2)
            .chip(configuration.isPressed ? .controlPressed : hovering ? .controlHover : .clear).focusRing(focused)
            .contentShape(Rectangle()).onHover { hovering = $0 }
            .padding(.horizontal, -5).padding(.vertical, -2)
    }
}

/// Camera clocks write 2021:08:31 07:09:15.
enum CaptureLabel {
    private static let camera = formatter("yyyy:MM:dd HH:mm:ss"), shown = formatter("d MMM yyyy, HH:mm:ss")

    private static func formatter(_ format: String) -> DateFormatter {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_GB_POSIX")
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.dateFormat = format
        return formatter
    }

    static func text(_ capture: String) -> String { camera.date(from: capture).map(shown.string) ?? capture }
}

struct SidebarRowStyle: ButtonStyle {
    var selected = false
    var notice = false
    @Environment(\.isEnabled) private var enabled
    @Environment(\.isFocused) private var focused
    @ViewState private var hovering = false

    func makeBody(configuration: Configuration) -> some View {
        SidebarRowBody(look: ControlLook(hovering: hovering, pressed: configuration.isPressed, focused: focused, enabled: enabled, active: selected),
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
        label
            .foregroundStyle(!look.enabled ? Color.disabledInk : look.active ? .active : look.hovering || notice ? .ink : .restInk)
            .padding(.horizontal, 6).frame(maxWidth: .infinity, alignment: .leading).frame(height: 23)
            .chip(look.active ? .selected : look.pressed ? .controlPressed : look.hovering && look.enabled || notice ? .control : .clear)
            .focusRing(look.focused && look.enabled)
            .contentShape(Rectangle())
            .padding(.horizontal, -6)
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

    var body: some View {
        let edits = lib.previewPhoto(photo).edits
        let inUse = withoutPanel(title, edits, correctable: photo.correctable) != edits
        PanelSection {
            Button {
                // The panel below moves, so show where it went.
                withAnimation(reduceMotion ? nil : .easeOut(duration: 0.14)) { open.toggle() }
            } label: {
                SectionHeader(title: title, hovering: hovering, open: open)
            }.buttonStyle(BareButtonStyle()).onHover { hovering = $0 }
                .accessibilityValue((open ? "Expanded" : "Collapsed") + (inUse ? ", in use" : ""))
            .overlay(alignment: .leading) {
                // Only a panel that changes the photo has something to switch off, so the eye also says which do.
                if inUse || peeking {
                    Image(systemName: lib.heldPanel == title ? "eye.slash" : "eye")
                        .font(.system(size: 11, weight: .medium)).foregroundStyle(Color.active)
                        .frame(width: 28, height: Style.headerHeight, alignment: .trailing).contentShape(Rectangle())
                        .gesture(DragGesture(minimumDistance: 0).updating($peeking) { _, pressed, _ in pressed = true })
                        .help("Hold to see the photo without \(title)").accessibilityLabel("Preview without \(title)")
                        .padding(.leading, layout.panelInset + Style.axis - 7 - 28)
                }
            }
            .onChange(of: peeking) { lib.heldPanel = peeking ? title : nil }
        } content: {
            if open {
                content().padding(.horizontal, layout.panelInset).padding(.bottom, 14)
            }
        }
    }
}

/// The photo as it looks with one Develop panel switched off. Equal to the edits when that panel changes nothing.
func withoutPanel(_ title: String, _ current: Edits, correctable: Bool) -> Edits {
    var edits = current
    switch title {
    case "Basic":
        edits.basic = nil
        edits.exposure = 0
        edits.warmth = 0
        edits.tint = nil
        edits.white = nil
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
        if correctable && !edits.profile.usesEngine { edits.lens = false }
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
