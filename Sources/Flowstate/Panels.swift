import SwiftUI
import Grain

struct SectionTitle: View {
    @Environment(\.workspaceAppearance) private var appearance
    let text: String
    var quiet = false
    init(_ text: String, quiet: Bool = false) { self.text = text; self.quiet = quiet }
    var body: some View {
        Text(text).font(.system(size: Style.heading, weight: .medium)).foregroundStyle(quiet ? appearance.caption : .ink).lineLimit(1)
    }
}

/// What stays as it was when Crop or a closed panel takes the views away.
struct PanelMemory {
    var open = [String: Bool]()
    var curve = CurveMode.region
    var mixer = "Hue", grading = "Three-way"
}

private struct InspectorLayoutKey: EnvironmentKey {
    static let defaultValue = WorkspaceLayout.Inspector(size: .zero)
}

extension EnvironmentValues {
    var inspectorLayout: WorkspaceLayout.Inspector {
        get { self[InspectorLayoutKey.self] }
        set { self[InspectorLayoutKey.self] = newValue }
    }
}

struct Inspector: View {
    /// The room of a permanent scroll bar, as with a mouse. The panels leave it free also while there is no bar.
    /// The curve and the close-up are as high as they are wide. When the panels followed the width a bar left them,
    /// it made everything fit, went away and was needed again, forever. Bars that fade away take no room.
    @Environment(\.workspaceAppearance) private var appearance
    @ViewState private var bar = Self.barRoom
    private static var barRoom: CGFloat {
        NSScroller.preferredScrollerStyle == .legacy ? NSScroller.scrollerWidth(for: .regular, scrollerStyle: .legacy) : 0
    }
    @Bindable var lib: Library
    let photo: Photo

    private var edits: Edits { lib.previewPhoto(photo).edits }
    private var displayed: Photo {
        var item = lib.cropPreview(photo)
        if let preview = lib.previewEdits(for: photo) { item.edits = preview }
        else if lib.develop && lib.before { item.edits = item.initialEdits }
        return item
    }

    var body: some View {
        GeometryReader { geometry in
            inspector(size: geometry.size)
        }.clipped()
        // A mouse was plugged in, or the setting changed.
        .onReceive(NotificationCenter.default.publisher(for: NSScroller.preferredScrollerStyleDidChangeNotification)) { _ in bar = Self.barRoom }
    }

    private func inspector(size: CGSize) -> some View {
        let width = max(0, size.width - bar)
        let layout = WorkspaceLayout.Inspector(size: size, panelWidth: width)
        let hasMasks = lib.masking && !lib.masks.items.isEmpty
        let shortMasks = hasMasks && size.height < 540
        // The window frame already takes space above and below the inspector.
        // A shorter title bar leaves the top of Highlights showing below Contrast at minimum size.
        let titleGap = shortMasks ? max(0, 32 - TopBar.height) : 0
        let maskInset = 2 * ((shortMasks ? Style.edge : Style.groupGap) - appearance.frame.edge) + titleGap
        let bottomInset = hasMasks ? maskInset : lib.develop && appearance == .islands ? Style.headerHeight / 2 : 0
        let strip = MaskStrip(appearance: appearance, session: lib.masks)
        let name = strip.nameRow.padding(.horizontal, layout.panelInset).disabled(lib.originalOffline)
        return VStack(spacing: 0) {
            DraftContent { histogram(layout, compact: shortMasks, open: shortMasks ? $shortHistogramOpen : $histogramOpen) }
            if lib.develop {
                Hairline()
                HStack(spacing: 14) {
                    tool(.adjust, !lib.toolOpen && !lib.masking, "Edit", "Edit") { lib.send(.finishTool) }
                    tool(.crop, lib.cropTool, "Crop", "Crop and rotate (R)") { lib.send(.crop) }
                    tool(.heal, lib.healing, "Heal", "Remove spots (Q)") { lib.send(.heal) }
                    tool(.mask, lib.masking, "Masks", "Masks (⇧W)") { lib.send(.mask) }
                    Spacer(minLength: 0)
                }
                .padding(.leading, layout.panelInset + Style.axis - 7).frame(height: layout.toolbox)
                .disabled(lib.originalOffline)
                Group {
                    if lib.cropTool { CropPanel(lib: lib) } else if lib.healing { HealPanel(lib: lib) }
                }
                .disabled(lib.originalOffline)
            }
            Hairline()
            if hasMasks {
                strip.padding(.horizontal, layout.panelInset).disabled(lib.originalOffline)
                if !shortMasks { name }
                Hairline()
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                // A tool is one task with its own Done. The other panels come back with it.
                if lib.masking {
                    if shortMasks { name }
                    MaskPanel(session: lib.masks, inset: layout.panelInset, compact: shortMasks).disabled(lib.originalOffline)
                } else if lib.develop && !lib.toolOpen {
                    DraftContent { adjustments(layout) }.disabled(lib.originalOffline)
                }
                if !lib.toolOpen { facts(layout) }
                }
                .frame(width: width).frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.bottom, bottomInset)
            if lib.develop {
                let several = lib.selected.count > 1
                HStack(spacing: several ? 3 : 5) {
                    if several {
                        Button {
                            if NSApp.currentEvent?.modifierFlags.contains(.command) == true {
                                lib.autoSync.toggle()
                            } else {
                                lib.beginSettings(.syncSettings)
                            }
                        } label: { Text("Sync…").fixedSize().padding(.horizontal, 8).frame(maxWidth: .infinity) }
                        .disabled(lib.originalOffline)
                        .help("Sync selected settings (⇧⌘S). Command-click to toggle Auto Sync.")
                        Toggle(isOn: $lib.autoSync) { Text("Auto Sync").font(.system(size: Style.small)) }
                            .fixedSize().frame(height: 26)
                            .help("Apply each adjustment to all selected photos (⌥⇧⌘A to enable)")
                    }
                    let previous = lib.previousPhoto
                    Button { lib.applyPrevious() } label: { Text("Previous").fixedSize().padding(.horizontal, 8).frame(maxWidth: .infinity) }
                        .disabled(previous == nil || lib.originalOffline)
                        .help(previous.map { "Apply all settings from \($0.name), including crop (⌥⌘V)" } ?? "View another photo in Develop first")
                    DraftContent {
                        Button { lib.commit(photo, Edits(), reset: true) } label: {
                            Text("Reset").fixedSize().padding(.horizontal, 8).frame(maxWidth: .infinity)
                        }.disabled(edits == photo.initialEdits || lib.originalOffline)
                    }
                }
                .buttonStyle(PanelActionStyle()).padding(.horizontal, several ? 4 : Style.edge).frame(height: layout.footer)
            }
        }
        .font(.system(size: Style.body)).controlSize(.small).buttonStyle(BareButtonStyle())
        .toggleStyle(StudioToggleStyle())
        .environment(\.inspectorLayout, layout)
        .foregroundStyle(Color.ink)
        .onDisappear { lib.draft = nil }
    }

    /// What the camera wrote. Closed in Develop, where the photo is worked on and not read about.
    private func facts(_ layout: WorkspaceLayout.Inspector) -> some View {
        let open = lib.develop ? $factsInDevelop : $factsInLibrary
        return PanelSection {
            Button { open.wrappedValue.toggle() } label: { SectionHeader(title: "Metadata", open: open.wrappedValue) }
                .accessibilityValue(open.wrappedValue ? "Expanded" : "Collapsed")
        } content: {
            if open.wrappedValue {
                VStack(alignment: .leading, spacing: 6) {
                    detail("Camera", photo.displayCamera)
                    if photo.uncheckedDNG { detail("DNG", "Camera not yet checked") }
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
                        }.buttonStyle(ValueButtonStyle()).help("Edit credit, copyright and keywords for the selection")
                    }
                    detail("Copyright", photo.copyright ?? "")
                    detail("Keywords", photo.keywords.joined(separator: ", "))
                    let folder = photo.url.deletingLastPathComponent().path
                    HStack(spacing: 7) {
                        field("Folder")
                        Button { Finder.reveal(photo.url) } label: {
                            Text(folder).lineLimit(1).truncationMode(.head)
                        }.buttonStyle(ValueButtonStyle()).help(folder + "\nShow the original in Finder")
                    }
                    if lib.isDuplicate(photo) { detail("Duplicate", "Identical file in library") }
                }.padding(.horizontal, layout.panelInset).padding(.bottom, 14)
            }
        }
    }

    @AppStorage("inspector.metadata.library") private var factsInLibrary = true
    @AppStorage("inspector.metadata.develop") private var factsInDevelop = false
    @ViewState private var histogramOpen = true

    // A short Masks panel opens with the plot folded. Opening it here leaves Edit alone.
    @ViewState private var shortHistogramOpen = false

    private func histogram(_ layout: WorkspaceLayout.Inspector, compact: Bool, open: Binding<Bool>) -> some View {
        // The plot needs no title. Its shooting data stays when it is folded away.
        let settings = lib.shootingSettings(photo)
        let shot = settings.components(separatedBy: "  ·  ")
        return VStack(spacing: 0) {
            if open.wrappedValue {
                Histogram(lib: lib, photo: displayed, warnings: lib.develop).frame(height: layout.histogram + (compact ? 6 : 12))
            }
            Button { open.wrappedValue.toggle() } label: {
                HStack(spacing: 0) {
                    ForEach(shot, id: \.self) { part in
                        // The number in 8.8 mm, ƒ/1.8, 1/640 s or ISO 125.
                        Figures(part, heavy: part.range(of: #"\d[\d./]*"#, options: .regularExpression).map { [$0] } ?? [], quiet: true)
                            .lineLimit(1).allowsTightening(true).font(.figures(Style.body))
                        Spacer(minLength: 4)
                    }
                    DisclosureMark(open: open.wrappedValue)
                }.foregroundStyle(appearance.caption).frame(height: 27).contentShape(Rectangle())
            }
            .help(open.wrappedValue ? "Hide the histogram" : "Show the histogram")
            .accessibilityLabel("Histogram, " + settings).accessibilityValue(open.wrappedValue ? "Expanded" : "Collapsed")
            if !lib.develop { rating.padding(.leading, Style.axis).padding(.top, 4).padding(.bottom, 8) }
        }.padding(.horizontal, layout.panelInset).padding(.top, 8)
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
                .accessibilityLabel(star == 1 ? "Rate 1 star" : "Rate \(star) stars")
                .accessibilityAddTraits(photo.rating == star ? .isSelected : [])
                .accessibilityHint(photo.rating == star ? "Clear rating" : "")
            }
            Spacer()
            Button { lib.mark { $0.flag = photo.flag == .pick ? .none : .pick } } label: {
                Glyph(.pick, size: 15).foregroundStyle(photo.flag == .pick ? Color.active : .restInk).contentShape(Rectangle())
            }.help("Pick (P). Shift-P picks and moves to the next photo.").accessibilityLabel("Pick").accessibilityAddTraits(photo.flag == .pick ? .isSelected : [])
            Button { lib.mark { $0.flag = photo.flag == .reject ? .none : .reject } } label: {
                Glyph(.reject, size: 13).foregroundStyle(photo.flag == .reject ? Color.danger : .restInk).contentShape(Rectangle())
            }.help("Reject (X). Shift-X rejects and moves to the next photo.").accessibilityLabel("Reject").accessibilityAddTraits(photo.flag == .reject ? .isSelected : [])
        }.font(.system(size: 13)).frame(height: 19)
    }

    private func adjustments(_ layout: WorkspaceLayout.Inspector) -> some View {
        VStack(spacing: 0) {
            section("Basic", open: true) { basic }
            section("Tone Curve") {
                CurvePanel(value: staged(\.curves, CurveEdits()), lib: lib, photo: displayed)
            }
            let monochrome = edits.profile.isMonochrome
            section(monochrome ? EditGroup.grayMixer.title : EditGroup.mixer.title) {
                MixerPanel(value: colourEdits, monochrome: monochrome, tab: $lib.panels.mixer)
            }
            section("Colour Grading") { GradingPanel(value: colourEdits, selected: $lib.panels.grading) }
            section("Grain", open: true) {
                GrainPanel(lib: lib, type: grainType, value: staged(\.finishing, FinishingEdits()))
            }
            GlowPanel(value: stage(\.glow), lib: lib)
            section("Detail") {
                DetailPanel(value: staged(\.finishing, FinishingEdits()), lib: lib, photo: displayed)
            }
            section("Lens Corrections") {
                LensPanel(value: staged(\.finishing, FinishingEdits()), photo: displayed,
                          originalRevision: lib.originalRevision)
            }
            section("Transform") {
                TransformPanel(value: staged(\.finishing, FinishingEdits()), lib: lib, photo: photo).id(photo.id)
            }
            section("Effects") { EffectsPanel(value: staged(\.finishing, FinishingEdits())) }
            section("Calibration") { CalibrationPanel(value: colourEdits) }
        }
        .environment(\.finishEdit, { lib.finishAdjustment(on: photo.id) })
    }

    private func section<Content: View>(_ label: String, open: Bool = false, @ViewBuilder content: @escaping () -> Content) -> some View {
        Fold(title: label, initiallyOpen: open, lib: lib, photo: photo) {
            content().adjustmentGroup(label)
        }
    }

    var grainType: Binding<GrainType> { setting(\.grainType) }

    private var basic: some View {
        let values = staged(\.basic, BasicEdits())
        let rainbow = Color.railRainbow
        return VStack(alignment: .leading, spacing: 0) {
            let mono = values.wrappedValue.profile.isMonochrome
            named("Profile", edited: mono) {
                StudioPicker("Profile", selection: setting(\.profile), options: Profile.allCases, photo: photo.id, inline: .leading, edited: mono,
                             hover: { lib.hover(.profile($0), inside: $1) }) { $0.title }
                Button { lib.monochrome() } label: { Text("B&W").padding(.horizontal, 6) }
                    .buttonStyle(ToolButtonStyle(active: mono, word: true, width: nil, height: 20)).help("Black and white (V)").accessibilityLabel("Black and white")
            }
            if rawPhoto, let loaded, loaded.partialDamage || loaded.primaryOnly || loaded.estimatedColour || loaded.lensWarning || loaded.isoWarning != nil {
                VStack(alignment: .leading, spacing: 2) {
                    if loaded.partialDamage { Text("Part of this file is damaged.") }
                    if loaded.primaryOnly { Text("Only the first exposure is used.") }
                    if loaded.lensWarning { Text("Some lens corrections weren't applied.") }
                    if let warning = loaded.isoWarning { Text(warning) }
                    if loaded.estimatedColour {
                        Text(loaded.estimatedWhiteBalance ? "White balance, colour and exposure are estimated." : "Colour and exposure are estimated.")
                    }
                }
                .font(.system(size: Style.small)).captionInk()
                .fixedSize(horizontal: false, vertical: true)
                .padding(.leading, Style.axis).padding(.bottom, 4)
            }
            named("WB", edited: whiteBalance.wrappedValue != "As Shot") {
                StudioPicker("White balance", selection: whiteBalance,
                             options: ["As Shot", "Auto"] + (rawPhoto ? WhiteBalance.presets.map(\.0) : ["Daylight", "Cloudy", "Tungsten"]),
                             photo: photo.id, inline: .leading,
                             edited: whiteBalance.wrappedValue != "As Shot") { $0 }
                Button {
                    lib.before = false
                    lib.send(.balance)
                } label: {
                    Image(systemName: "eyedropper").font(.system(size: 13))
                }.buttonStyle(ToolButtonStyle(active: lib.sampling, width: 26, height: 20)).padding(.trailing, -Style.bleed).help("Click a neutral area in the photo (W)").accessibilityLabel("Pick white balance")
            }
            // Without the photo there is no As Shot number to show or to start from.
            let white = shownWhite(edits), neutral = asShot ?? white ?? WhiteBalance(6000, 0)
            let placeholder = white == nil ? "As Shot" : nil
            DevelopSlider("Temp", value: balance(\.temperature), range: photo.temperatureRange, neutral: neutral.temperature,
                          colors: Color.railTemperature, placeholder: placeholder, unit: "kelvin")
            DevelopSlider("Tint", value: balance(\.tint), range: -150...150, neutral: neutral.tint,
                          colors: Color.railTint, placeholder: placeholder)
            groupTitle("Tone", .tone)
                .overlay(alignment: .bottomTrailing) {
                    Button { lib.autoAdjust(photo, whiteBalance: false) } label: { Text("Auto").padding(.horizontal, 6) }
                        .buttonStyle(ToolButtonStyle(word: true, width: nil, height: 20)).padding(.trailing, -6)
                        .help("Set tone automatically").accessibilityLabel("Auto tone")
                }
            DevelopSlider("Exposure", value: stage(\.exposure), range: -5...5, digits: 2, unit: "EV")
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
            Text(name).accessibilityHidden(true).foregroundStyle(edited ? Color.active : .restInk).frame(width: Style.axis - 7, alignment: .trailing)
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
            if rawPhoto {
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
            guard let current = lib.active, current.id == photo.id else { return }
            if rawPhoto, choice != "Auto" {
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

    var colourEdits: Binding<ColourEdits> { staged(\.colour, ColourEdits()) }

    // Whether Temp and Tint hold absolute values. As Shot in Kelvin is known
    // once the photo has loaded. Finished pictures show 6500 and 0 for As Shot.
    // A keyboard target can retain this binding after switching between RAW and JPEG.
    private var rawPhoto: Bool { lib.active?.isRaw ?? photo.isRaw }
    private var loaded: EngineFrame? { lib.active.flatMap { lib.engineFrame(lib.previewPhoto($0)) } }
    private var asShot: WhiteBalance? { rawPhoto ? loaded?.asShotWhite : WhiteBalance(6500, 0) }

    private func shownWhite(_ edits: Edits) -> WhiteBalance? {
        rawPhoto ? edits.white ?? loaded?.asShotWhite : WhiteBalance(edits.temperature, edits.tintAmount)
    }

    func balance(_ key: WritableKeyPath<WhiteBalance, Double>) -> Binding<Double> {
        let stored = stage(\.self)
        return Binding(get: { (shownWhite(stored.wrappedValue) ?? WhiteBalance(6000, 0))[keyPath: key] }, set: {
            guard var white = shownWhite(stored.wrappedValue) else { return }
            white[keyPath: key] = $0
            if rawPhoto {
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
            guard let current = lib.active, !lib.originalOffline else { return }
            var staged = lib.previewPhoto(current)
            staged.edits[keyPath: key] = value
            lib.draft = staged
            lib.before = false
        })
    }

    private func staged<T: Equatable>(_ key: WritableKeyPath<Edits, T?>, _ neutral: T) -> Binding<T> {
        let binding = stage(key)
        return Binding(get: { binding.wrappedValue ?? neutral }, set: { [lib] value in
            // Zero is an explicit choice when a RAW starts with Colour Noise.
            binding.wrappedValue = value == neutral && lib.active?.initialEdits[keyPath: key] == nil ? nil : value
        })
    }

    private func field(_ title: String) -> some View {
        Text(title).foregroundStyle(appearance.caption).frame(width: Style.axis - 7, alignment: .trailing)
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
            guard let current = lib.active, current.id == photo.id else { return }
            var updated = lib.previewPhoto(current).edits
            updated[keyPath: key] = value
            lib.commit(current, updated)
        })
    }
}

private extension Edits {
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
    static let width: CGFloat = 12
    let open: Bool
    var body: some View {
        Image(systemName: open ? "chevron.down" : "chevron.left")
            .font(.system(size: 9, weight: .bold)).captionInk().frame(width: Self.width, alignment: .trailing)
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

/// Only a panel that changes the photo has something to switch off, so the eye also says which do.
struct PanelEye: View {
    @Environment(\.inspectorLayout) private var layout
    let title: String
    let lib: Library
    let inUse: Bool
    @GestureState private var peeking = false

    var body: some View {
        ZStack {
            if inUse || peeking {
                Image(systemName: lib.heldPanel == title ? "eye.slash" : "eye")
                    .font(.system(size: 11, weight: .medium)).foregroundStyle(Color.active)
                    .frame(width: 28, height: Style.headerHeight, alignment: .trailing).contentShape(Rectangle())
                    .gesture(DragGesture(minimumDistance: 0).updating($peeking) { _, pressed, _ in pressed = true })
                    .help("Hold to see the photo without \(title)")
                    .accessibilityElement().accessibilityLabel("Preview without \(title)")
                    .accessibilityValue(lib.heldPanel == title ? "On" : "Off").accessibilityAddTraits(.isButton)
                    .accessibilityAction { lib.toggleEye(title) }
                    .padding(.leading, layout.panelInset + Style.axis - 7 - 28)
            }
        }
        .onChange(of: peeking) { lib.heldPanel = peeking ? title : nil }
    }
}

private struct Fold<Content: View>: View {
    @Environment(\.inspectorLayout) private var layout
    let title: String
    let lib: Library
    let photo: Photo
    let initiallyOpen: Bool
    @ViewState private var hovering = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let content: () -> Content

    init(title: String, initiallyOpen: Bool, lib: Library, photo: Photo, @ViewBuilder content: @escaping () -> Content) {
        self.title = title
        self.lib = lib
        self.photo = photo
        self.content = content
        self.initiallyOpen = initiallyOpen
    }

    var body: some View {
        let edits = lib.previewPhoto(photo).edits, open = lib.panels.open[title] ?? initiallyOpen
        let inUse = withoutPanel(title, edits) != edits
        PanelSection {
            Button {
                // The panel below moves, so show where it went.
                withAnimation(reduceMotion ? nil : .easeOut(duration: 0.14)) { lib.panels.open[title] = !open }
            } label: {
                SectionHeader(title: title, hovering: hovering, open: open)
            }.buttonStyle(BareButtonStyle()).onHover { hovering = $0 }
                .accessibilityValue((open ? "Expanded" : "Collapsed") + (inUse ? ", in use" : ""))
            .overlay(alignment: .leading) { PanelEye(title: title, lib: lib, inUse: inUse) }
        } content: {
            if open {
                content().padding(.horizontal, layout.panelInset).padding(.bottom, 14)
            }
        }
    }
}

/// The photo as it looks with one Develop panel switched off. Equal to the edits when that panel changes nothing.
func withoutPanel(_ title: String, _ current: Edits) -> Edits {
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
    case EditGroup.mixer.title: edits.reset([.mixer])
    case EditGroup.grayMixer.title: edits.reset([.grayMixer])
    case "Colour Grading": edits.colour?.grading = [:]
    case "Calibration":
        edits.colour?.primaries = [:]
        edits.colour?.shadowTint = 0
    case "Detail":
        edits.finishing?.sharpen = 0
        edits.finishing?.luminance = 0
        edits.finishing?.chroma = 0
    case "Lens Corrections":
        edits.finishing?.distortion = 0
        edits.finishing?.lensAmount = 0
    case "Transform":
        edits.finishing?.perspective = nil
        edits.finishing?.vertical = 0
        edits.finishing?.horizontal = 0
        edits.finishing?.rotation = 0
        edits.finishing?.aspect = 0
        edits.finishing?.scale = 100
        edits.finishing?.offsetX = 0
        edits.finishing?.offsetY = 0
    case "Effects": edits.finishing?.amount = 0
    case "Glow": edits.glow = nil
    case "Grain": edits.finishing?.grain = 0
    default: break
    }
    return edits
}
