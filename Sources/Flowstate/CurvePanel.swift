import SwiftUI
import Grain

enum CurveMode: String, CaseIterable {
    case region = "Parametric", composite = "RGB", red = "Red", green = "Green", blue = "Blue"

    @MainActor var colour: Color {
        switch self {
        case .region, .composite: .ink
        case .red: Color(red: 1, green: 0.39, blue: 0.39)
        case .green: Color(red: 0.36, green: 0.84, blue: 0.46)
        case .blue: Color(red: 0.35, green: 0.63, blue: 1)
        }
    }

    var key: WritableKeyPath<CurveEdits, PointCurve> {
        switch self {
        case .region, .composite: \.composite
        case .red: \.red
        case .green: \.green
        case .blue: \.blue
        }
    }
}

struct CurvePanel: View {
    @Binding var value: CurveEdits
    let lib: Library
    let photo: Photo
    @Environment(\.finishEdit) private var finishEdit
    @Environment(\.focusPhoto) private var focusPhoto
    @ViewState private var selected: Int?
    @ViewState private var dragging: Int?
    @ViewState private var startAmount = 0.0
    @ViewState private var splitter: Int?

    private var mode: CurveMode { lib.panels.curve }
    private var curve: PointCurve { mode == .region ? value.parametric : value[keyPath: mode.key] }

    var body: some View {
        VStack(spacing: 5) {
            HStack(spacing: 2) {
                ForEach(CurveMode.allCases, id: \.self) { item in
                    Button {
                        lib.panels.curve = item
                        selected = nil
                    } label: {
                        Group {
                            if item == .region { Image(systemName: "point.topleft.down.to.point.bottomright.curvepath").scaleEffect(x: 1, y: -1) }
                            else { Circle().fill(item.colour).frame(width: 12, height: 12) }
                        }
                    }.buttonStyle(ToolButtonStyle(active: mode == item, width: 23)).help(item.rawValue + " curve").accessibilityLabel(item.rawValue + " curve")
                }
                Spacer(minLength: 0)
                Button {
                    value = CurveEdits()
                    selected = nil
                    finishEdit()
                } label: { Text("Reset").fixedSize().padding(.horizontal, 5) }
                    .buttonStyle(ToolButtonStyle(width: nil)).padding(.trailing, -5).disabled(value == CurveEdits()).help("Reset all curves")
            }.buttonStyle(BareButtonStyle())
            VStack(spacing: 0) {
                graph
                if mode == .region { crossovers }
            }
            .background {
                if lib.keyboard.inspectValues {
                    SliderRow(keyboard: lib.keyboard, enabled: false, focused: false,
                              focus: {}, step: { _, _, _ in }, numbers: graphNumbers).frame(width: 0, height: 0)
                }
            }
            if mode == .region {
                VStack(spacing: 0) {
                    DevelopSlider(.curveHighlights, value: $value.highlights)
                    DevelopSlider(.curveLights, value: $value.lights)
                    DevelopSlider(.curveDarks, value: $value.darks)
                    DevelopSlider(.curveShadows, value: $value.shadows)
                }
            } else {
                pointActions
            }
        }
        .onChange(of: photo.id) { selected = nil }
    }

    private var graphNumbers: [SliderRow.Number] {
        if mode == .region {
            let controls: [EditControl] = [.curveShadowSplit, .curveMidtoneSplit, .curveHighlightSplit]
            return controls.enumerated().map { offset, control in
                let split = splitValue(offset + 1)
                return .init(control: control, write: { split.wrappedValue = $0 })
            }
        }
        let channel = mode == .composite ? "composite" : mode.rawValue.lowercased()
        return curve.points.indices.prefix(2).map { index in
            let point = pointValue(index)
            return .init(control: .curvePoint, targets: [channel, String(index)], write: { point.wrappedValue = $0 })
        }
    }

    private func pointValue(_ index: Int) -> Binding<Double> {
        Binding(get: { EditControl.curvePoint.displayed(curve.points[index].y) }, set: { output in
            guard curve.points.indices.contains(index) else { return }
            let point = curve.points[index]
            selected = value[keyPath: mode.key].place(CurvePoint(point.x, EditControl.curvePoint.stored(output)), at: index)
            finishEdit()
        })
    }

    private func splitValue(_ index: Int) -> Binding<Double> {
        Binding(get: { value.splits[index] }, set: {
            moveSplit(index, to: $0)
            finishEdit()
        })
    }

    private var graph: some View {
        GeometryReader { geo in
            ZStack {
                Color.well
                Histogram(lib: lib, photo: photo, curveBackground: true).saturation(0).opacity(0.58)
                Canvas { context, size in
                    let current = curve
                    let w = size.width, h = size.height
                    var grid = Path()
                    for i in 1...3 {
                        let x = w * Double(i) / 4, y = h * Double(i) / 4
                        grid.move(to: CGPoint(x: x, y: 0))
                        grid.addLine(to: CGPoint(x: x, y: h))
                        grid.move(to: CGPoint(x: 0, y: y))
                        grid.addLine(to: CGPoint(x: w, y: y))
                    }
                    grid.move(to: CGPoint(x: 0, y: h))
                    grid.addLine(to: CGPoint(x: w, y: 0))
                    context.stroke(grid, with: .color(.white.opacity(0.10)), lineWidth: 0.5)
                    if mode == .region, let dragging {
                        let splits = value.splits
                        let rect = CGRect(x: splits[dragging] * w / 100, y: 0,
                                          width: (splits[dragging+1] - splits[dragging]) * w / 100, height: h)
                        context.fill(Path(rect), with: .color(.white.opacity(0.12)))
                    }
                    var path = Path()
                    path.move(to: CGPoint(x: 0, y: h * (1 - current.sample(0))))
                    for i in 1...255 {
                        let x = Double(i) / 255
                        path.addLine(to: CGPoint(x: w * x, y: h * (1 - current.sample(x))))
                    }
                    context.stroke(path, with: .color(.well), lineWidth: 3)
                    context.stroke(path, with: .color(mode.colour), lineWidth: 1.5)
                    if mode != .region {
                        for (index, point) in current.points.enumerated() {
                            let rect = CGRect(x: w * point.x - 3.5, y: h * (1 - point.y) - 3.5, width: 7, height: 7)
                            let dot = Path(ellipseIn: rect)
                            context.fill(dot, with: .color(selected == index ? .active : .well))
                            context.stroke(dot, with: .color(mode.colour), lineWidth: 1.3)
                        }
                    }
                }
            }
            .accessibilityRepresentation {
                if mode != .region {
                    VStack {
                        ForEach(curve.points.indices, id: \.self) { index in
                            let point = curve.points[index]
                            Slider(value: pointValue(index), in: EditControl.curvePoint.slider.range, step: 1) {
                                Text("\(mode.rawValue) curve, input \(Int((point.x * 255).rounded())), output")
                            }.accessibilityValue("\(Int((point.y * 255).rounded()))")
                        }
                    }
                }
            }
            .hold(.crosshair, dragging: mode == .region ? .resizeUpDown : .closedHand,
                  help: mode == .region ? "Drag vertically in a tonal region" : "Click to add a point. Drag a point to move it.") {
                dragCurve($0, size: geo.size)
            } ended: { _ in keep() } reset: { dragging = nil }
        }.aspectRatio(1, contentMode: .fit)
    }

    private func keep() {
        finishEdit()
        focusPhoto()
    }

    private func dragCurve(_ event: Press, size: CGSize) {
        guard size.width > 0, size.height > 0 else { return }
        let x = event.point.x / size.width
        let y = 1 - event.point.y / size.height
        if mode == .region {
            let fields = [\CurveEdits.shadows, \.darks, \.lights, \.highlights]
            let bounds = value.splits
            let region = dragging ?? (1...3).filter { bounds[$0] <= x * 100 }.count
            let key = fields[region]
            if dragging == nil {
                dragging = region
                startAmount = value[keyPath: key]
            }
            let fullRange = size.height * (bounds[region+1] - bounds[region]) / 100 * 0.45
            let amount = startAmount - event.translation.height * 100 / max(fullRange, 1)
            value[keyPath: key] = min(100, max(-100, amount.rounded()))
        } else {
            var updated = curve
            if dragging == nil {
                dragging = updated.points.firstIndex { point in
                    hypot((point.x - x) * size.width, (point.y - y) * size.height) < 8
                }
                if let dragging {
                    selected = dragging
                    return
                }
            }
            let index = updated.place(CurvePoint(x, y), at: dragging)
            selected = index
            dragging = index
            value[keyPath: mode.key] = updated
        }
    }

    private func moveSplit(_ index: Int, to x: Double) {
        let bounds = value.splits
        let keys = [\CurveEdits.shadowSplit, \.midtoneSplit, \.highlightSplit]
        value[keyPath: keys[index-1]] = min(bounds[index+1] - 1, max(bounds[index-1] + 1, x.rounded()))
    }

    private var crossovers: some View {
        GeometryReader { geo in
            let width = geo.size.width
            ZStack(alignment: .topLeading) {
                LinearGradient(colors: [.black, Color(white: 0.75)], startPoint: .leading, endPoint: .trailing)
                    .frame(height: 5)
                ForEach(1...3, id: \.self) { index in
                    let split = [EditControl.curveShadowSplit, .curveMidtoneSplit, .curveHighlightSplit][index - 1].slider
                    Image(systemName: "triangle.fill").font(.system(size: 10))
                        .foregroundStyle(splitter == index ? .active : Color.quietInk)
                        .accessibilityRepresentation {
                            Slider(value: splitValue(index), in: split.range, step: 1) {
                                Text("Tone Curve, " + split.name)
                            }.accessibilityValue("\(Int(value.splits[index]))%")
                        }
                        .position(x: value.splits[index] * width / 100, y: 10)
                }
            }
            .frame(width: width, height: 17)
            .hold(.resizeLeftRight, help: "Drag the handles to change the tonal regions") { event in
                guard width > 0 else { return }
                let x = event.point.x * 100 / width
                let bounds = value.splits
                guard let index = splitter ?? (1...3).min(by: { abs(bounds[$0] - x) < abs(bounds[$1] - x) }) else { return }
                splitter = index
                moveSplit(index, to: x)
            } ended: { _ in keep() } reset: { splitter = nil }
        }.frame(height: 17)
    }

    private var pointActions: some View {
        HStack(spacing: 5) {
            if let selected, curve.points.indices.contains(selected) {
                let point = curve.points[selected]
                Text("Input \(Int((point.x * 255).rounded()))    Output \(Int((point.y * 255).rounded()))")
                    .font(.figures(Style.body)).lineLimit(1)
                Button {
                    value[keyPath: mode.key].remove(selected)
                    self.selected = nil
                    finishEdit()
                } label: { Image(systemName: "minus.circle") }
                    .disabled(selected == 0 || selected == curve.points.count - 1).help("Remove selected point").accessibilityLabel("Remove selected point")
            } else {
                Text(mode.rawValue + " point curve").captionInk()
            }
            Spacer(minLength: 0)
            Button("Linear") {
                value[keyPath: mode.key] = PointCurve()
                selected = nil
                finishEdit()
            }.disabled(curve == PointCurve()).help("Reset this channel")
        }.buttonStyle(BareButtonStyle()).frame(height: 21)
    }
}
