import Grain
import GrainZig
import Metal
import StudioMetal
import SwiftUI

private struct BasicWidthKey: EnvironmentKey {
    static let defaultValue: CGFloat = 0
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
    var basicWidth: CGFloat {
        get { self[BasicWidthKey.self] }
        set { self[BasicWidthKey.self] = newValue }
    }

    var finishEdit: @MainActor () -> Void {
        get { self[FinishEditKey.self] }
        set { self[FinishEditKey.self] = newValue }
    }
}

struct DevelopRail: View {
    private let slider: DevelopSlider

    init(_ title: String, value: Binding<Double>, range: ClosedRange<Double> = -100...100,
         neutral: Double = 0, digits: Int = 0, colors: [Color] = [], setting: Bool = false) {
        slider = DevelopSlider(title, value: value, range: range, neutral: neutral,
                               digits: digits, colors: colors, compact: true, setting: setting)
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
    private let resetWhenNeutral: Bool
    @Environment(\.isEnabled) private var enabled
    @Environment(\.finishEdit) private var finishEdit
    @Environment(\.targetAdjustment) private var targetAdjustment
    @Environment(\.activeAdjustment) private var activeAdjustment
    @Environment(\.basicWidth) private var basicWidth
    @ViewState private var drag = SliderScale.Drag()
    @GestureState private var pressed = false
    @ViewState private var editing = false
    @ViewState private var hovering = false
    @ViewState private var hoveringValue = false
    @FocusState private var focused: Bool

    init(_ title: String, value: Binding<Double>, range: ClosedRange<Double> = -100...100,
         neutral: Double = 0, digits: Int = 0, colors: [Color] = [], compact: Bool = false,
         setting: Bool = false, resetWhenNeutral: Bool = false) {
        self.title = title
        _value = value
        self.scale = SliderScale(range, digits: digits, neutral: neutral)
        self.colors = colors
        self.compact = compact
        self.setting = setting
        self.resetWhenNeutral = resetWhenNeutral
    }

    private var label: String {
        let amount = scale.rounded(value)
        let sign = scale.range.lowerBound < 0 && amount > 0 ? "+" : ""
        return sign + String(format: "%.*f", scale.digits, amount)
    }

    // Keep the editable field ungrouped so decimal input stays unambiguous.
    private var readout: String {
        guard basicWidth > 0 else { return label }
        let amount = scale.rounded(value)
        if scale.range.lowerBound >= 1000 { return amount.formatted() }
        guard amount != 0 else { return label }
        return (amount < 0 ? "−\u{2009}" : "+\u{2009}") + String(format: "%.*f", scale.digits, abs(amount))
    }

    private func commit(_ amount: Double) {
        guard value != amount else { return }
        value = amount
        finishEdit()
    }

    private func reset() {
        focused = true
        if resetValue() { finishEdit() }
    }

    func resetValue() -> Bool {
        guard value != scale.neutral || resetWhenNeutral else { return false }
        value = scale.neutral
        return true
    }

    private func step(_ direction: Int, coarse: Bool = false, fine: Bool = false) {
        commit(scale.stepped(value, direction: direction, coarse: coarse, fine: fine))
    }

    var body: some View {
        let row = SliderScale.row(basicWidth: basicWidth)
        HStack(spacing: row.gap) {
            if !compact {
                let active = activeAdjustment == title
                // Long names use the panel margin, so the rail keeps its length and the text its size.
                ViewThatFits(in: .horizontal) {
                    Text(title)
                    Text(title).tracking(-0.5)
                }
                .foregroundStyle(!enabled ? Color.disabledInk : edited ? .ink : .quietInk)
                .lineLimit(1)
                // The slider that + and − move.
                .background { if active { Color.clear.chip(.selected).padding(.horizontal, -4) } }
                .frame(width: row.label_width + 8, height: row.label_height, alignment: .trailing).contentShape(Rectangle())
                .padding(.leading, -8)
                .gesture(TapGesture(count: 2).exclusively(before: TapGesture()).onEnded { gesture in
                    focused = true
                    switch gesture {
                    case .first: reset()
                    case .second: targetAdjustment(title, $value, scale.range, scale.digits)
                    }
                })
                .help("Click to target \(title) for + and −. Double-click to reset.")
            }
            GeometryReader { geo in
                ZStack {
                    rail(geo.size).allowsHitTesting(false)
                    Color.clear
                }
                .frame(width: geo.size.width, height: geo.size.height)
                .contentShape(Rectangle())
                .gesture(slide(width: geo.size.width))
                .simultaneousGesture(TapGesture(count: 2).onEnded { reset() })
                .onHover { hovering = $0 }
                .pointer(.resizeLeftRight, dragging: pressed ? .resizeLeftRight : nil)
                .accessibilityElement().accessibilityLabel(title).accessibilityValue(label)
                .accessibilityAdjustableAction { step($0 == .increment ? 1 : -1) }
            }
            if !compact {
                Group {
                    if editing {
                        SliderEntry(label: label, scale: scale) { amount in
                            editing = false
                            if let amount { commit(amount) }
                        }
                        .pointer(.iBeam)
                    } else {
                        Text(readout).monospacedDigit()
                            .fixedSize()
                            .foregroundStyle(!enabled ? Color.disabledInk : edited ? .active : hoveringValue ? .ink : .quietInk)
                            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .trailing)
                            .background(alignment: .trailing) {
                                // Shows that the number can be typed or dragged.
                                if hoveringValue, enabled { Color.clear.chip(.well).padding(.trailing, -4) }
                            }
                            .contentShape(Rectangle()).gesture(slide(width: nil)).onHover { hoveringValue = $0 }
                            .pointer(.resizeLeftRight, dragging: pressed ? .resizeLeftRight : nil)
                            .help("Click to type a value or drag to adjust. Hold Shift for fine control.")
                    }
                }.frame(width: row.field_width, height: row.field_height)
            }
        }
        .padding(.trailing, row.trailing)
        .font(.system(size: Style.body)).frame(height: compact ? row.rail_height : row.label_height)
        .focusable().focusEffectDisabled().focused($focused)
        .onKeyPress(keys: [.upArrow, .downArrow], phases: [.down, .repeat]) { key in
            guard !editing else { return .ignored }
            step(key.key == .upArrow ? 1 : -1, coarse: key.modifiers.contains(.shift),
                 fine: key.modifiers.contains(.option))
            return .handled
        }
    }

    private var edited: Bool { scale.rounded(value) != scale.neutral }

    private func rail(_ size: CGSize) -> some View {
        SliderRail(position: scale.layout(value, width: size.width).centre,
                   neutral: setting ? 0 : scale.layout(scale.neutral, width: size.width).centre, edited: !setting && edited, colors: colors, bright: setting,
                   look: ControlLook(hovering: hovering, pressed: drag.active, focused: focused, enabled: enabled, active: false))
            .frame(width: size.width, height: size.height)
    }

    private func slide(width: Double?) -> some Gesture {
        DragGesture(minimumDistance: 0).updating($pressed) { _, state, _ in state = true }.onChanged { event in
            if let next = scale.update(&drag, value: value, startX: event.startLocation.x,
                                       x: event.location.x, width: width, fine: NSEvent.modifierFlags.contains(.shift)) {
                value = next
            }
            if drag.active { focused = true }
        }.onEnded { _ in
            switch drag.end(scrub: width == nil) {
            case .commit: finishEdit()
            case .edit:
                focused = true
                editing = true
            case .idle: break
            }
        }
    }
}

@MainActor private enum SliderSurface {
    static let ready = SGSliderRenderer.prepare(shader: SliderScale.shader, uniformSize: UInt(SliderScale.uniformSize))
    static let space = CGColorSpace(name: CGColorSpace.sRGB)!

    static func image(_ data: Data, width: Int, height: Int) -> CGImage? {
        guard let provider = CGDataProvider(data: data as CFData) else { return nil }
        let format = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
        return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
                       space: space, bitmapInfo: CGBitmapInfo(rawValue: format), provider: provider,
                       decode: nil, shouldInterpolate: false, intent: .defaultIntent)
    }
}

/// Exercise the same pipeline as the live rail, without a visible window.
@MainActor func checkSliderMetal() throws -> Bool {
    guard MTLCreateSystemDefaultDevice() != nil else { return false }
    guard SliderSurface.ready else { throw Failure("Metal slider pipeline unavailable.") }
    let scale = SliderScale(-5...5, digits: 2)
    func render(_ value: Double, highlighted: Bool) throws -> Data {
        let stops: [SIMD4<Float>] = [[1, 0, 0, 1], [0, 0, 1, 1]]
        guard let parameters = scale.uniforms(value, width: 112, height: 20, highlighted: highlighted, stops: stops),
              let bytes = SGSliderRenderer.sample(parameters, width: 224, height: 40),
              bytes.count == 224 * 40 * 4,
              let image = SliderSurface.image(bytes, width: 224, height: 40),
              let displayed = image.dataProvider?.data else { throw Failure("Metal slider sample failed.") }
        return displayed as Data
    }
    let middle = try render(0, highlighted: false)
    let right = try render(5, highlighted: true)
    // BGRA, with points mapped to two pixels. Check transparency, a tick,
    // both ends of the gradient, and movement of the opaque silver thumb.
    func index(_ x: Int, _ y: Int) -> Int { (y * 2 * 224 + x * 2) * 4 }
    let left = index(10, 10), blue = index(100, 10), centre = index(56, 10), end = index(106, 10)
    guard middle[3] == 0, middle[index(6, 6) + 3] > 0,
          middle[left + 2] > middle[left], middle[blue] > middle[blue + 2],
          middle[centre + 3] == 255, middle[centre + 1] > 90,
          right[centre + 1] < 10, right[end + 1] > middle[centre + 1] else {
        throw Failure("Metal slider geometry or colour mismatch.")
    }
    return true
}

/// AppKit provides explicit select-all on first activation on macOS 14.
private struct SliderEntry: NSViewRepresentable {
    let label: String
    let scale: SliderScale
    let end: (Double?) -> Void

    func makeNSView(context: Context) -> NSTextField {
        let field = NSTextField(string: label)
        field.delegate = context.coordinator
        field.font = .monospacedDigitSystemFont(ofSize: 12, weight: .regular)
        field.alignment = .right
        field.isBordered = false
        field.backgroundColor = NSColor(Color.well)
        field.textColor = NSColor(Color.ink)
        field.focusRingType = .none
        DispatchQueue.main.async { field.selectText(nil) }
        return field
    }

    func updateNSView(_ field: NSTextField, context: Context) {}
    func makeCoordinator() -> Coordinator { Coordinator(self) }

    @MainActor final class Coordinator: NSObject, NSTextFieldDelegate {
        let entry: SliderEntry
        private var cancelled = false
        init(_ entry: SliderEntry) { self.entry = entry }

        func controlTextDidEndEditing(_ notification: Notification) {
            guard let field = notification.object as? NSTextField else { return }
            entry.end(cancelled ? nil : entry.scale.parse(field.stringValue))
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
