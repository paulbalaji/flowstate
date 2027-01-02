import Grain
import SwiftUI

extension Binding where Value == [String: ColourControl] {
    func channel(_ name: String) -> Binding<ColourControl> {
        Binding<ColourControl>(
            get: { wrappedValue[name] ?? .init() },
            set: { wrappedValue[name] = $0 == ColourControl() ? nil : $0 }
        )
    }
}

extension Binding where Value == ColourEdits {
    func grayBand(_ name: String) -> Binding<Double> {
        Binding<Double>(
            get: { wrappedValue.grayMixer?[name] ?? 0 },
            set: { wrappedValue.setGrayMixer(name, value: $0) }
        )
    }
}

private func swatch(_ degrees: Double, saturation: Double? = nil, brightness: Double = 0.78) -> Color {
    let hue = (degrees + 360).truncatingRemainder(dividingBy: 360)
    // Keep the blue end of a track visible against the panel. Wheels supply their own saturation.
    let blue = max(0, 1 - abs(hue - 240) / 75)
    return Color(hue: hue / 360, saturation: saturation ?? (0.82 - 0.27 * blue), brightness: brightness)
}

struct MixerPanel: View {
    @Binding var value: ColourEdits
    let monochrome: Bool
    @Binding var tab: String
    private let sections = ["Hue", "Saturation", "Luminance"]

    var body: some View {
        if monochrome {
            VStack(spacing: 0) {
                ForEach(ColourEdits.names.indices, id: \.self) { index in
                    let name = ColourEdits.names[index]
                    DevelopSlider(.grayMix, value: $value.grayBand(name), title: name, colors: luminanceColors(ColourEdits.hues[index]), target: name)
                }
            }
        } else {
            hsl
        }
    }

    private func luminanceColors(_ hue: Double) -> [Color] {
        [swatch(hue, saturation: 0.30, brightness: 0.55), swatch(hue), swatch(hue, saturation: 0.24, brightness: 1)]
    }

    private var hsl: some View {
        VStack(spacing: 0) {
            TabRow(items: sections + ["All"], selection: $tab) { $0 }.padding(.bottom, 2)
            ForEach(sections, id: \.self) { section in
                if tab == section || tab == "All" {
                    if tab == "All" { PanelTitle(section) }
                    ForEach(ColourEdits.names.indices, id: \.self) { index in
                        let name = ColourEdits.names[index]
                        let hue = ColourEdits.hues[index]
                        let band = $value.mixer.channel(name)
                        switch section {
                        case "Hue":
                            DevelopSlider(.mixerHue, value: band.hue, title: name, colors: [swatch(hue - 32), swatch(hue + 32)], target: name)
                        case "Saturation":
                            DevelopSlider(.mixerSaturation, value: band.saturation, title: name, colors: [Color(white: 0.5), swatch(hue)], target: name)
                        default:
                            DevelopSlider(.mixerLuminance, value: band.luminance, title: name, colors: luminanceColors(hue), target: name)
                        }
                    }.adjustmentGroup("Colour Mixer " + section)
                }
            }
        }
    }
}

struct CalibrationPanel: View {
    @Binding var value: ColourEdits

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            PanelTitle("Shadows")
            DevelopSlider(.shadowTint, value: $value.shadowTint, colors: [swatch(120), swatch(300)])
            ForEach(ColourEdits.primaryNames.indices, id: \.self) { index in
                let name = ColourEdits.primaryNames[index]
                let primary = $value.primaries.channel(name)
                let hue = Double(index * 120)
                PanelRule(soft: true).padding(.top, 4)
                PanelTitle("\(name) Primary")
                VStack(spacing: 0) {
                    DevelopSlider(.primaryHue, value: primary.hue, colors: [swatch(hue - 40), swatch(hue + 40)], target: name)
                    DevelopSlider(.primarySaturation, value: primary.saturation, colors: [Color(white: 0.5), swatch(hue)], target: name)
                }.adjustmentGroup(name + " Primary")
            }
        }
    }
}

struct GradingPanel: View {
    @Binding var value: ColourEdits
    @Binding var selected: String
    @Environment(\.inspectorLayout) private var layout

    var body: some View {
        VStack(spacing: 9) {
            HStack(spacing: 3) {
                tab("Three-way", "circle.grid.3x3.fill")
                tab("Shadows", "circle")
                tab("Midtones", "circle.inset.filled")
                tab("Highlights", "circle.fill")
                tab("Global", "circle.lefthalf.filled")
            }.buttonStyle(BareButtonStyle()).padding(.vertical, 3).frame(maxWidth: .infinity)
            if selected == "Three-way" {
                wheel("Midtones")
                HStack(spacing: 0) {
                    wheel("Shadows").frame(maxWidth: .infinity)
                    wheel("Highlights").frame(maxWidth: .infinity)
                }
            } else {
                let band = $value.grading.channel(selected)
                wheel(selected, single: true)
                VStack(spacing: 0) {
                    DevelopSlider(.gradingHue, value: band.hue, colors: stride(from: 0.0, through: 360, by: 60).map { swatch($0) }, target: selected)
                    DevelopSlider(.gradingSaturation, value: band.saturation,
                                  colors: [Color(white: 0.5), swatch(band.wrappedValue.hue)], target: selected)
                    DevelopSlider(.gradingLuminance, value: band.luminance, target: selected)
                }.adjustmentGroup("Colour Grading " + selected)
            }
            if selected != "Global" {
                PanelRule()
                VStack(spacing: 0) {
                    DevelopSlider(.gradingBlending, value: $value.blending)
                    DevelopSlider(.gradingBalance, value: $value.balance)
                }.padding(.vertical, 4)
            }
        }
    }

    private func tab(_ name: String, _ image: String) -> some View {
        Button { selected = name } label: {
            Group {
                if name == "Three-way" {
                    VStack(spacing: 1) {
                        Circle().stroke(lineWidth: 1.8).frame(width: 5, height: 5)
                        HStack(spacing: 2) {
                            ForEach(0..<2, id: \.self) { _ in Circle().stroke(lineWidth: 1.8).frame(width: 5, height: 5) }
                        }
                    }
                } else { Image(systemName: image).font(.system(size: 15)) }
            }.frame(width: 16, height: 16)
        }.buttonStyle(ToolButtonStyle(active: selected == name, width: 25)).accessibilityLabel(name).help(name)
    }

    private func wheel(_ name: String, single: Bool = false) -> some View {
        GradeWheel(label: name, size: single ? layout.singleWheel : layout.wheel, showRail: !single,
                   control: $value.grading.channel(name))
    }
}

struct GradeWheel: View {
    let label: String
    let size: CGFloat
    let showRail: Bool
    @Binding var control: ColourControl
    @Environment(\.finishEdit) private var finishEdit
    @Environment(\.focusPhoto) private var focusPhoto

    private func wheelSlider(_ control: EditControl, _ amount: Binding<Double>) -> some View {
        let slider = control.slider
        return Slider(value: Binding(get: { amount.wrappedValue }, set: {
            amount.wrappedValue = $0
            finishEdit()
        }), in: slider.range, step: 1) {
            Text("Colour Grading \(label), \(slider.name)")
        }.accessibilityValue("\(Int(amount.wrappedValue))" + (slider.unit.isEmpty ? "" : " " + slider.unit))
    }

    private var radius: Double { size * 0.5 }
    private var radians: Double { control.hue * .pi / 180 }
    private var colours: [Color] {
        stride(from: 360.0, through: 0, by: -30).map { swatch($0, saturation: 0.96, brightness: 0.55) }
    }

    var body: some View {
        VStack(spacing: 7) {
            Text(label).fontWeight(.medium).foregroundStyle(Color.ink)
            ZStack {
                Circle().fill(AngularGradient(colors: colours, center: .center))
                Circle().fill(RadialGradient(colors: [Color(white: 0.5), .clear], center: .center, startRadius: 0, endRadius: radius))
                Circle().stroke(Color.black.opacity(0.6), lineWidth: 2)
                    .overlay(Circle().stroke(.white.opacity(0.7), lineWidth: 0.8).padding(1))
                    .frame(width: 12, height: 12)
                    .offset(x: cos(radians) * radius * control.saturation / 100,
                            y: -sin(radians) * radius * control.saturation / 100)
                // The hue on the rim. A wheel without a colour has none to show.
                if control.saturation > 0 {
                    Circle().fill(swatch(control.hue, saturation: 0.9, brightness: 0.6))
                        .frame(width: 8, height: 8)
                        .offset(x: cos(radians) * (radius + 8), y: -sin(radians) * (radius + 8))
                }
            }
            .frame(width: size, height: size)
            .accessibilityRepresentation {
                // The single wheel already has these sliders beneath it.
                if showRail {
                    VStack {
                        wheelSlider(.gradingHue, $control.hue)
                        wheelSlider(.gradingSaturation, $control.saturation)
                    }
                }
            }
            .hold(.crosshair, dragging: .closedHand, round: true,
                  help: "\(label) · Hue \(Int(control.hue))° · Saturation \(Int(control.saturation)) · Double-click to reset") { press in
                let x = press.point.x - radius
                let y = radius - press.point.y
                var updated = control
                updated.saturation = min(100, hypot(x, y) / radius * 100).rounded()
                updated.hue = (atan2(y, x) * 180 / .pi + 360).rounded().truncatingRemainder(dividingBy: 360)
                control = updated
            } ended: { press in
                if press.double { control = ColourControl() }
                finishEdit()
                focusPhoto()
            }
            .padding(.vertical, 8)
            if showRail {
                DevelopRail(EditControl.gradingLuminance.slider.name, value: $control.luminance, range: EditControl.gradingLuminance.slider.range)
                    .adjustmentGroup("Colour Grading " + label)
                    .frame(width: size)
                    .help("Luminance \(Int(control.luminance))")
            }
        }
    }
}
