import Grain
import GrainZig
import SwiftUI

private struct SliderFocus: FocusedValueKey {
    typealias Value = Bool
}

extension FocusedValues {
    var slider: Bool? {
        get { self[SliderFocus.self] }
        set { self[SliderFocus.self] = newValue }
    }
}

private struct FocusPhotoKey: EnvironmentKey {
    static let defaultValue: @MainActor () -> Void = {}
}

private struct FinishEditKey: EnvironmentKey {
    static let defaultValue: @MainActor () -> Void = {}
}

private extension sg_slider_geometry {
    var centre: Double { thumb_x + thumb_size / 2 }
}

extension Color {
    // Rails whose colour tells the photographer which way to move.
    static let railTemperature = [Color(red: 0.27, green: 0.47, blue: 0.80), Color(white: 0.58), Color(red: 0.84, green: 0.70, blue: 0.26)]
    static let railTint = [Color(red: 0.31, green: 0.66, blue: 0.36), Color(white: 0.58), Color(red: 0.73, green: 0.36, blue: 0.72)]
    static let railRainbow = [Color(white: 0.42), Color(white: 0.5), Color(red: 0.33, green: 0.50, blue: 0.78),
                              Color(red: 0.36, green: 0.65, blue: 0.42), Color(red: 0.83, green: 0.60, blue: 0.28), Color(red: 0.78, green: 0.32, blue: 0.28)]
}

extension EnvironmentValues {
    var focusPhoto: @MainActor () -> Void {
        get { self[FocusPhotoKey.self] }
        set { self[FocusPhotoKey.self] = newValue }
    }

    var finishEdit: @MainActor () -> Void {
        get { self[FinishEditKey.self] }
        set { self[FinishEditKey.self] = newValue }
    }
}

struct DevelopRail: View {
    private let slider: DevelopSlider

    init(_ title: String, value: Binding<Double>, range: ClosedRange<Double> = -100...100,
         neutral: Double = 0, digits: Int = 0, colors: [Color] = [], setting: Bool = false, unit: String = "") {
        slider = DevelopSlider(title, value: value, range: range, neutral: neutral,
                               digits: digits, colors: colors, compact: true, setting: setting, unit: unit)
    }

    var body: some View { slider }
}

struct DevelopSlider: View {
    private let title: String
    @Binding private var value: Double
    private let scale: SliderScale
    private let colors: [Color]
    private let compact: Bool
    /// A preference such as thumbnail size, which has no edited state to show.
    private let setting: Bool
    private let unit: String
    @Environment(\.isEnabled) private var enabled
    // Shown in place of a value that is not known yet. The slider waits.
    private let placeholder: String?
    @Environment(\.focusPhoto) private var focusPhoto
    @Environment(\.finishEdit) private var finishEdit
    @Environment(\.adjustmentSection) private var section
    @Environment(\.targetAdjustment) private var targetAdjustment
    @Environment(\.activeAdjustment) private var activeAdjustment
    @Environment(Library.self) private var lib
    @ViewState private var token: UUID?
    @ViewState private var drag = SliderScale.Drag()
    @GestureState private var pressed = false
    @ViewState private var clicks = DoubleClick()
    @ViewState private var nameClicks = DoubleClick()
    @ViewState private var editing = false
    @ViewState private var hovering = false
    @ViewState private var hoveringValue = false
    @FocusState private var focused: Bool

    init(_ title: String, value: Binding<Double>, range: ClosedRange<Double> = -100...100,
         neutral: Double = 0, digits: Int = 0, colors: [Color] = [], compact: Bool = false,
         setting: Bool = false, placeholder: String? = nil, unit: String = "") {
        self.title = title
        self.placeholder = placeholder
        _value = value
        self.scale = SliderScale(range, digits: digits, neutral: neutral)
        self.colors = colors
        self.compact = compact
        self.setting = setting
        self.unit = unit
    }

    private var available: Bool { enabled && placeholder == nil }

    private var label: String {
        if let placeholder { return placeholder }
        let amount = scale.rounded(value)
        let sign = scale.range.lowerBound < 0 && amount > 0 ? "+" : ""
        return sign + String(format: "%.*f", scale.digits, amount)
    }

    // Keep the editable field ungrouped so decimal input stays unambiguous.
    private var readout: String {
        guard placeholder == nil else { return label }
        let amount = scale.rounded(value)
        if scale.range.lowerBound >= 1000 { return amount.formatted() }
        guard amount != 0, scale.range.lowerBound < 0 else { return label }
        return (amount < 0 ? "−\u{2009}" : "+\u{2009}") + String(format: "%.*f", scale.digits, abs(amount))
    }

    private var spokenTitle: String {
        if section == "Basic" { return title == "Temp" ? "Temperature" : title }
        return section.isEmpty ? title : section + ", " + title
    }

    private var spokenValue: String {
        if let placeholder { return placeholder }
        if setting && unit == "%" { return value.formatted(.percent.precision(.fractionLength(0))) }
        return unit.isEmpty ? label : label + " " + unit
    }

    private func commit(_ amount: Double) {
        guard value != amount else { return }
        value = amount
        finishEdit()
    }

    private func reset() {
        if resetValue() { finishEdit() }
    }

    func resetValue() -> Bool {
        guard value != scale.neutral else { return false }
        value = scale.neutral
        return true
    }

    private func step(_ direction: Int, coarse: Bool = false, fine: Bool = false) {
        commit(scale.stepped(value, direction: direction, coarse: coarse, fine: fine))
    }

    var body: some View {
        let row = SliderScale.row
        HStack(spacing: row.gap) {
            if !compact {
                let active = activeAdjustment == title
                // Long names use the panel margin, so the rail keeps its length and the text its size.
                ViewThatFits(in: .horizontal) {
                    Text(title)
                    Text(title).tracking(-0.5)
                }
                .foregroundStyle(!available ? Color.disabledInk : edited ? .active : .restInk)
                .lineLimit(1)
                // The slider that + and − move.
                .background { if active { Color.clear.chip(.selected).padding(.horizontal, -4) } }
                .frame(width: row.label_width + 8, height: row.label_height, alignment: .trailing).contentShape(Rectangle())
                .padding(.leading, -8)
                // One gesture that acts at once. By the end of the wait for a second click Tab may have moved
                // on, and next to another tap macOS 15 did not report that wait at all.
                .simultaneousGesture(TapGesture().onEnded {
                    focused = true
                    if nameClicks.ends(at: .now) { reset() } else { targetAdjustment(title, $value, scale.range, scale.digits) }
                })
                .accessibilityHidden(true)
                .help("Click to target \(title) for + and −. Double-click to reset.")
            }
            GeometryReader { geo in
                ZStack {
                    rail(geo.size).allowsHitTesting(false)
                    Color.clear
                }
                .frame(width: geo.size.width, height: geo.size.height)
                #if TIMING
                .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { WindowTiming.sliders[title] = $0 }
                #endif
                .contentShape(Rectangle())
                .gesture(slide(width: geo.size.width))
                .onHover { hovering = $0 }
                .pointer(.resizeLeftRight, dragging: pressed ? .resizeLeftRight : nil)
                .accessibilityRepresentation {
                    Slider(value: Binding(get: { value }, set: { if available { commit(scale.rounded($0)) } }), in: scale.range) {
                        Text(spokenTitle)
                    }
                    .accessibilityValue(spokenValue)
                    .accessibilityAdjustableAction { direction in
                        guard available else { return }
                        step(direction == .increment ? 1 : -1)
                    }
                }
            }
            if !compact {
                Group {
                    if editing {
                        SliderEntry(label: label, scale: scale, keyboard: lib.keyboard) { amount, tabbed in
                            editing = false
                            if let amount { commit(amount) }
                            // Tab goes on to another control. Otherwise the next key is for the photo already.
                            if !tabbed { lib.keyboard.ask(nil) }
                            // Let AppKit finish moving to the next responder first.
                            DispatchQueue.main.async {
                                if let window = lib.keyboard.view?.window, window.firstResponder === window { focusPhoto() }
                            }
                        }
                        .accessibilityLabel(spokenTitle)
                        .pointer(.iBeam)
                    } else {
                        Text(unit == "°" ? readout + unit : readout).font(.figures(Style.body)).tracking(unit == "°" ? -0.5 : 0)
                            .fixedSize()
                            .foregroundStyle(!available ? Color.disabledInk : edited ? .active : hoveringValue ? .ink : .quietInk)
                            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .trailing)
                            .background(alignment: .trailing) {
                                // Shows that the number can be typed or dragged.
                                if hoveringValue, enabled { Color.clear.chip(.well).padding(.trailing, -4) }
                            }
                            .contentShape(Rectangle()).gesture(slide(width: nil)).onHover { hoveringValue = $0 }
                            .pointer(.resizeLeftRight, dragging: pressed ? .resizeLeftRight : nil)
                            .accessibilityHidden(true)
                            .help("Click to type a value or drag to adjust. Hold Shift for fine control.")
                    }
                }.frame(width: row.field_width, height: row.field_height, alignment: .trailing)
            }
        }
        .font(.system(size: Style.body)).frame(height: compact ? row.rail_height : row.label_height)
        .disabled(placeholder != nil)
        .focusable(available, interactions: .edit)
        .focusEffectDisabled().focused($focused).focusedValue(\.slider, true)
        .background(SliderRow(keyboard: lib.keyboard, enabled: enabled && placeholder == nil, focused: focused, focus: { focused = true }, step: { step($0, coarse: $1, fine: $2) }))
        .onChange(of: pressed) { if !pressed { release() } }
        .onDisappear { release() }
        .onKeyPress(keys: [.upArrow, .downArrow, .leftArrow, .rightArrow], phases: [.down, .repeat]) { key in
            guard !editing, available, key.modifiers.isDisjoint(with: [.command, .control]) else { return .ignored }
            step(key.key == .upArrow || key.key == .rightArrow ? 1 : -1, coarse: key.modifiers.contains(.shift),
                 fine: key.modifiers.contains(.option))
            return .handled
        }
    }

    private var edited: Bool { scale.rounded(value) != scale.neutral }

    private func rail(_ size: CGSize) -> some View {
        SliderRail(position: scale.layout(value, width: size.width).centre,
                   neutral: setting ? nil : scale.layout(scale.neutral, width: size.width).centre, edited: !setting && edited, colors: colors,
                   look: ControlLook(hovering: hovering, pressed: drag.active, focused: focused, enabled: available, active: false))
            .frame(width: size.width, height: size.height)
    }

    private func release() {
        guard let token else { return }
        if lib.keyboard.drag?.id == token { lib.cancelSlider() }
        self.token = nil
        drag = SliderScale.Drag()
    }

    private func slide(width: Double?) -> some Gesture {
        DragGesture(minimumDistance: 0).updating($pressed) { _, state, _ in state = true }.onChanged { event in
            if token == nil {
                token = lib.beginSlider()
                focused = true
            }
            guard lib.ownsDrag(token) else { return }
            if let next = scale.update(&drag, value: value, startX: event.startLocation.x,
                                       x: event.location.x, width: width, fine: NSEvent.modifierFlags.contains(.shift)) {
                value = next
            }
        }.onEnded { event in
            defer { release() }
            guard lib.ownsDrag(token) else { return }
            lib.keyboard.drag = nil
            switch drag.end(scrub: width == nil) {
            case .commit:
                finishEdit()
                focusPhoto()
            case .edit:
                focused = true
                editing = true
            case .idle: break
            }
            if width != nil, clicks.ends(event) { reset() }
        }
    }
}

/// Takes the keyboard once it is in the window. SwiftUI may put it there later than the next update on macOS 15.
final class EntryField: NSTextField {
    weak var keyboard: WorkspaceKeys.Focus?

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil { release() }
        else { DispatchQueue.main.async { [weak self] in self?.takeKeyboard() } }
    }

    /// Only while the number is still open, so a late call never opens it again.
    @discardableResult func takeKeyboard() -> Bool {
        guard window != nil, keyboard?.entry === self else { return false }
        if currentEditor() == nil { selectText(nil) }
        return currentEditor() != nil
    }

    func release() { if keyboard?.entry === self { keyboard?.entry = nil } }
}

/// AppKit provides explicit select-all on first activation on macOS 14.
private struct SliderEntry: NSViewRepresentable {
    let label: String
    let scale: SliderScale
    let keyboard: WorkspaceKeys.Focus
    let end: (_ amount: Double?, _ tabbed: Bool) -> Void

    func makeNSView(context: Context) -> NSTextField {
        let field = EntryField(string: label)
        field.delegate = context.coordinator
        field.font = .figures(Style.body)
        field.alignment = .right
        field.isBordered = false
        field.backgroundColor = NSColor(Color.well)
        field.textColor = NSColor(Color.ink)
        field.focusRingType = .none
        field.keyboard = keyboard
        keyboard.entry = field
        return field
    }

    func updateNSView(_ field: NSTextField, context: Context) {}
    func makeCoordinator() -> Coordinator { Coordinator(self) }

    @MainActor final class Coordinator: NSObject, NSTextFieldDelegate {
        let entry: SliderEntry
        private var cancelled = false
        init(_ entry: SliderEntry) { self.entry = entry }

        func controlTextDidEndEditing(_ notification: Notification) {
            guard let field = notification.object as? EntryField else { return }
            field.release()
            let movement = notification.userInfo?[NSText.movementUserInfoKey] as? Int
            entry.end(cancelled ? nil : entry.scale.parse(field.stringValue),
                      movement == NSTextMovement.tab.rawValue || movement == NSTextMovement.backtab.rawValue)
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
            if selector == #selector(NSResponder.cancelOperation(_:)) {
                cancelled = true
                control.window?.makeFirstResponder(nil)
                return true
            }
            guard let event = NSApp.currentEvent, event.type == .keyDown,
                  event.keyCode == 126 || event.keyCode == 125 else { return false }
            let value = entry.scale.parse(textView.string) ?? entry.scale.parse(entry.label) ?? 0
            let next = entry.scale.stepped(value, direction: event.keyCode == 126 ? 1 : -1,
                                           coarse: event.modifierFlags.contains(.shift),
                                           fine: event.modifierFlags.contains(.option))
            textView.string = String(format: "%.*f", entry.scale.digits, next)
            textView.selectAll(nil)
            return true
        }
    }
}

/// Two presses that stay in place. On macOS 15 SwiftUI also takes a drag for the first click,
/// so a click soon after a drag would reset what was just set.
private struct DoubleClick {
    private var last: Date?

    mutating func ends(_ press: DragGesture.Value) -> Bool {
        guard hypot(press.translation.width, press.translation.height) < 4 else { last = nil; return false }
        return ends(at: press.time)
    }

    mutating func ends(at time: Date) -> Bool {
        if let last, time.timeIntervalSince(last) < NSEvent.doubleClickInterval { self.last = nil; return true }
        last = time
        return false
    }
}

/// A drag on a curve or a wheel. It belongs to the photo it started on: photo keys wait for the
/// release, and Esc or a change of photo ends it without saving.
private struct PhotoDrag: ViewModifier {
    let pressed: GestureState<Bool>
    let changed: (DragGesture.Value) -> Void
    let reset: () -> Void
    let doubleClick: () -> Void
    @Environment(Library.self) private var lib
    @Environment(\.finishEdit) private var finishEdit
    @Environment(\.focusPhoto) private var focusPhoto
    @ViewState private var token: UUID?
    @ViewState private var clicks = DoubleClick()

    func body(content: Content) -> some View {
        content.gesture(DragGesture(minimumDistance: 0).updating(pressed) { _, state, _ in state = true }.onChanged { event in
            if token == nil { token = lib.beginSlider() }
            guard lib.ownsDrag(token) else { return }
            changed(event)
        }.onEnded { event in
            defer { release() }
            guard lib.ownsDrag(token) else { return }
            lib.keyboard.drag = nil
            if clicks.ends(event) { doubleClick() }
            finishEdit()
            focusPhoto()
        })
        .onChange(of: pressed.wrappedValue) { if !pressed.wrappedValue { release() } }
        .onDisappear { release() }
    }

    private func release() {
        guard let token else { return }
        if lib.keyboard.drag?.id == token { lib.cancelSlider() }
        self.token = nil
        reset()
    }
}

extension View {
    func photoDrag(_ pressed: GestureState<Bool>, changed: @escaping (DragGesture.Value) -> Void, reset: @escaping () -> Void = {},
                   doubleClick: @escaping () -> Void = {}) -> some View {
        modifier(PhotoDrag(pressed: pressed, changed: changed, reset: reset, doubleClick: doubleClick))
    }
}
