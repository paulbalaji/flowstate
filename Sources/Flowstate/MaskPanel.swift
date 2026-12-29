import Grain
import SwiftUI

/// The right column while Masking is open: the selected mask's own sliders.
/// The list of masks floats over the photo in `MaskListPanel`.
struct MaskPanel: View {
    @Environment(\.workspaceAppearance) private var appearance
    let session: MaskSession
    let inset: CGFloat
    /// Keeps + and − on the sliders of this panel.
    static let group = "Masking"

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(session.newBrush ? "Brush" : session.selected?.name ?? "Masks").font(.system(size: Style.heading, weight: .medium)).foregroundStyle(Color.ink)
                .lineLimit(1).truncationMode(.middle).frame(height: Style.headerHeight).accessibilityAddTraits(.isHeader)
            if session.newer { notice("Made in a newer version. These masks can’t be shown or changed here. Reset removes them.") }
            else if session.items.isEmpty { empty }
            if session.brush.armed { brushControls }
            if let hint { notice(hint) }
            else if !session.newer, session.items.isEmpty { notice("Drag to draw a gradient, paint with Brush or select the subject.") }
            if let selected = session.selected, !session.newBrush {
                if selected.locked {
                    notice("\(selected.lockedTitle)\(selected.lockedKind?.hasPrefix("Local") == true ? " in a mask has" : " masks have") no effect yet. This one stays until you delete it.")
                } else { settings(selected) }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, inset).padding(.bottom, 16)
        .buttonStyle(.plain).font(.system(size: Style.body)).foregroundStyle(Color.restInk)
        .environment(\.finishEdit, { session.finishSlider() })
        .task(id: session.photo?.id) { await session.learnFrame() }
    }

    private var hint: String? {
        if session.brush.armed { return "Paint on the photo. Hold Option to erase." }
        guard let pending = session.pending else { return nil }
        return pending.radial ? "Drag on the photo from the centre." : "Drag on the photo."
    }

    private func notice(_ text: String) -> some View {
        Text(text).foregroundStyle(Color.restInk).fixedSize(horizontal: false, vertical: true).padding(.vertical, 8)
    }

    private var empty: some View {
        VStack(alignment: .leading, spacing: 2) {
            ForEach([false, true], id: \.self) { radial in
                Button { session.arm(radial: radial) } label: {
                    HStack(spacing: 8) {
                        MaskIcon(radial ? .radial : .linear).frame(width: 24)
                        Text(radial ? "Radial Gradient" : "Linear Gradient").foregroundStyle(Color.ink)
                        Spacer(minLength: 0)
                        Text(radial ? "⇧M" : "M").foregroundStyle(Color.quietInk)
                    }.padding(.horizontal, Style.bleed).frame(height: Style.row)
                }.buttonStyle(MaskKeyStyle(on: session.pending == .init(radial: radial, part: nil), wide: true))
                    .help("Hold Shift while you drag to keep it \(radial ? "round" : "level or upright")")
            }
            selection("Brush", icon: "paintbrush", on: session.newBrush) { session.armBrush() }
            selection("Subject", icon: "person.crop.rectangle") { session.selectSubject() }
        }.padding(.horizontal, -Style.bleed)
    }

    private func selection(_ title: String, icon: String, on: Bool = false, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: icon).frame(width: 24)
                Text(title).foregroundStyle(Color.ink)
                Spacer(minLength: 0)
            }.padding(.horizontal, Style.bleed).frame(height: Style.row)
        }.buttonStyle(MaskKeyStyle(on: on, wide: true)).accessibilityLabel(title)
    }

    private var brushControls: some View {
        @Bindable var brush = session.brush
        return VStack(alignment: .leading, spacing: 0) {
            DevelopSlider("Size", value: $brush.size, range: 1...100, neutral: 12).help("Change size with [ and ]")
            DevelopSlider("Feather", value: $brush.feather, range: 0...100, neutral: 50).help("Change feather with Shift and [ or ]")
            DevelopSlider("Flow", value: $brush.flow, range: 1...100, neutral: 100)
            Toggle("Follow edges", isOn: $brush.follow).toggleStyle(StudioToggleStyle())
                .onChange(of: brush.follow) { brush.prepareEdges(in: session) }
                .frame(height: Style.row)
                .help("Paint within an area of similar colour. Best for clear edges such as a skyline. Leave off for hair, fine leaves or soft shading.")
        }.environment(\.finishEdit, {})
    }

    private func settings(_ item: MaskItem) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            if let part = session.selectedPartIndex, item.parts[part].gradient?.radial == true {
                DevelopSlider("Feather", value: Binding(get: { session.selected?.parts[safe: part]?.gradient?.feather ?? 50 },
                                                        set: { session.soften($0) }), range: 0...100, neutral: 50)
            }
            limit(item)
            DevelopSlider("Amount", value: Binding(get: { session.selected?.amount ?? 100 }, set: { session.setAmount($0) }),
                          range: 0...200, neutral: 100)
            ForEach(Self.groups, id: \.name) { group in
                Text(group.name).foregroundStyle(Color.restInk).padding(.leading, Style.axis).padding(.top, Style.groupGap).padding(.bottom, 2)
                    .accessibilityAddTraits(.isHeader)
                ForEach(group.sliders) { slider in
                    DevelopSlider(slider.name, value: Binding(get: { session.selected?.values[safe: slider.id] ?? 0 },
                                                              set: { session.slide(slider.id, $0) }),
                                  range: slider.range, digits: slider.digits,
                                  colors: Self.colours[slider.name] ?? [])
                }
            }
        }
        .adjustmentGroup(Self.group)
        // A typed value or a drag belongs to the mask it began on.
        .id(item.id)
    }

    @ViewBuilder private func limit(_ item: MaskItem) -> some View {
        HStack {
            Text("Limit to").accessibilityHidden(true)
            Spacer()
            LimitMenu(session: session, mode: session.mode).frame(width: 130)
                .chip(appearance == .dark ? .clear : appearance.selectedKey)
        }.frame(height: Style.row)
        if session.mode == .brightness {
            end("From", \.low, 0)
            end("To", \.high, 100)
        } else if session.mode == .colour {
            let samples = item.limit?.picks ?? []
            HStack(spacing: 5) {
                ForEach(samples.indices, id: \.self) { index in
                    let rgb = samples[index]
                    Button { session.removeSample(index) } label: {
                        Circle().fill(Color(.sRGB, red: Double(rgb[0]) / 255, green: Double(rgb[1]) / 255, blue: Double(rgb[2]) / 255))
                            .overlay(Circle().stroke(Color.restInk, lineWidth: 1)).frame(width: 18, height: 18)
                    }
                    .accessibilityLabel("Remove sample \(index + 1), \(MaskSession.channels(rgb))")
                    .help("Remove sample \(index + 1)")
                }
                Spacer(minLength: 0)
                if session.picking {
                    Button("Done") { session.stopPicking() }
                } else if samples.count < 5 {
                    Button("Add sample") { session.chooseLimit(.colour) }
                }
            }.frame(height: Style.row)
            end("Width", \.width, 50).disabled(samples.isEmpty)
            if session.picking {
                notice(session.guide == nil ? "Reading original…" : "Click or drag to sample up to five colours. Or use the arrow keys and Return.")
            }
        }
    }

    private func end(_ name: String, _ key: WritableKeyPath<MaskLimit, Double>, _ neutral: Double) -> some View {
        DevelopSlider(name, value: Binding(get: { session.selected?.limit?[keyPath: key] ?? neutral },
                                          set: { session.changeLimit(key, $0) }), range: 0...100, neutral: neutral)
    }

    private static let colours: [String: [Color]] = ["Temp": [.blue, .yellow], "Tint": [.green, .purple]]
    private static let groups: [(name: String, sliders: [MaskSlider])] = MaskSlider.all.reduce(into: []) { groups, slider in
        if groups.last?.name == slider.group { groups[groups.count - 1].sliders.append(slider) }
        else { groups.append((slider.group, [slider])) }
    }
}

private struct LimitMenu: NSViewRepresentable {
    let session: MaskSession
    let mode: MaskSession.Mode

    final class Button: NSPopUpButton {
        weak var session: MaskSession?
        @objc func choose(_ item: NSMenuItem) {
            guard let mode = MaskSession.Mode(rawValue: item.title) else { return }
            session?.chooseLimit(mode)
        }
    }

    func makeNSView(context: Context) -> Button {
        let button = Button(frame: .zero, pullsDown: false)
        button.setAccessibilityLabel("Limit to")
        button.controlSize = .small
        for mode in MaskSession.Mode.allCases {
            button.addItem(withTitle: mode.rawValue)
            button.lastItem?.target = button
            button.lastItem?.action = #selector(Button.choose(_:))
        }
        return button
    }

    func updateNSView(_ button: Button, context: Context) {
        button.isBordered = context.environment.workspaceAppearance == .dark
        button.session = session
        button.isEnabled = context.environment.isEnabled
        button.selectItem(withTitle: mode.rawValue)
    }
}

extension MaskItem {
    /// A single gradient and its mask are one thing in the list, so one mark covers both.
    var inverted: Bool { parts.count == 1 ? invert != parts[0].invert : invert }
}

/// Flat keys for symbols and short words. Chosen ones get a lighter key.
struct MaskKeyStyle: ButtonStyle {
    var on = false
    var wide = false
    var size: CGFloat = 24
    @ViewState private var hovering = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .frame(minWidth: wide ? nil : size, minHeight: size)
            .background(on ? Color.selected : hovering || configuration.isPressed ? .control : .clear, in: RoundedRectangle(cornerRadius: Style.radius))
            .contentShape(Rectangle()).onHover { hovering = $0 }
            .accessibilityAddTraits(on ? .isSelected : [])
    }
}

/// Symbols that show what each thing does to the picture.
struct MaskIcon: View {
    enum Name: Equatable { case tool, linear, radial, group, combine(MaskCombine), invert(Bool) }
    let name: Name
    init(_ name: Name) { self.name = name }

    var body: some View {
        Canvas { context, _ in
            let ink = GraphicsContext.Shading.foreground
            func box(_ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat) -> CGRect { CGRect(x: x, y: y, width: w, height: h) }
            func line(_ a: CGPoint, _ b: CGPoint, _ width: CGFloat = 1.2) {
                var path = Path()
                path.addLines([a, b])
                context.stroke(path, with: ink, lineWidth: width)
            }
            let frame = Path(roundedRect: box(1.6, 2.6, 12.8, 10.8), cornerRadius: Style.radius / 3)
            switch name {
            case .tool:
                // A frame with a dark disc, the photo and the part of it that changes.
                context.stroke(frame, with: ink, lineWidth: 1.2)
                context.fill(Path(ellipseIn: box(5, 5, 6, 6)), with: ink)
            case .linear:
                context.stroke(frame, with: ink, lineWidth: 1.2)
                for (y, width) in [(5.2, 2.2), (8, 1.3), (10.6, 0.6)] { line(CGPoint(x: 3.4, y: y), CGPoint(x: 12.6, y: y), width) }
            case .radial:
                context.stroke(Path(ellipseIn: box(1.4, 3, 13.2, 10)), with: ink, style: StrokeStyle(lineWidth: 1.2, dash: [2, 1.6]))
                context.fill(Path(ellipseIn: box(4.8, 5.6, 6.4, 4.8)), with: ink)
            case .group:
                context.stroke(Path(box(2, 3, 8, 7)), with: ink, lineWidth: 1.2)
                context.stroke(Path(box(6, 6, 8, 7)), with: ink, lineWidth: 1.2)
            case .combine(let combine):
                let a = Path(ellipseIn: box(1.2, 3.4, 9.2, 9.2)), b = Path(ellipseIn: box(5.6, 3.4, 9.2, 9.2))
                switch combine {
                case .add: context.fill(a.union(b), with: ink)
                case .subtract:
                    context.fill(a.subtracting(b), with: ink)
                    context.stroke(b, with: ink, lineWidth: 1)
                case .intersect:
                    context.fill(a.intersection(b), with: ink)
                    context.stroke(a.union(b), with: ink, lineWidth: 1)
                }
            case .invert(let on):
                let disc = Path(ellipseIn: box(5, 5, 6, 6))
                context.stroke(frame, with: ink, lineWidth: 1.2)
                context.fill(on ? frame.subtracting(disc) : disc, with: ink)
            }
        }
        .frame(width: 16, height: 16).accessibilityHidden(true)
    }
}
