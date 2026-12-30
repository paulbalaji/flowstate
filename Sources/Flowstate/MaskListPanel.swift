import Grain
import SwiftUI

/// The list of masks, over the photo. It starts beside the sidebar, moves by its
/// title and folds into a strip of thumbnails. The photo keeps its place and size.
struct MaskListPanel: View {
    @Environment(\.workspaceAppearance) private var appearance
    let session: MaskSession
    let stage: CGSize
    @AppStorage("maskPanelRight") private var right = 0.0
    @AppStorage("maskPanelTop") private var top = 0.0
    @AppStorage("maskPanelFolded") private var folds = false
    /// A small window starts folded each time Masking opens.
    @ViewState private var opened = false
    @ViewState private var held: CGPoint?
    @ViewState private var size = CGSize.zero
    @ViewState private var listHeight: CGFloat = 0
    @ViewState private var rows = [String: CGRect]()
    @ViewState private var moving: (id: String, y: CGFloat)?

    private var rowRadius: CGFloat { Style.inside(appearance.maskRadius, by: Style.edge - Style.bleed + 1) }

    private static let width: CGFloat = 240, overlayHeight = Style.row + Style.groupGap

    private func place(_ right: CGFloat, _ top: CGFloat) -> WorkspaceLayout.Floating {
        WorkspaceLayout.Floating(stage: stage, panel: size, right: right, top: top, margin: appearance.maskGap)
    }

    var body: some View {
        let items = session.items, place = place(right, top), folded = place.tight ? !opened : folds
        VStack(alignment: .leading, spacing: 0) {
            bar(folded, tight: place.tight)
            appearance.rule.frame(height: 1)
            ScrollViewReader { reader in
                ScrollView {
                    Group { if folded { strip(items) } else { list(items).padding(.horizontal, Style.edge) } }
                        .padding(.vertical, 4)
                        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { listHeight = $0 }
                }
                .frame(height: min(listHeight, max(40, place.height - Style.headerHeight - 3 - (folded ? 0 : Self.overlayHeight + 1))))
                .scrollIndicators(folded ? .never : .automatic)
                // Return renames, which needs the whole list.
                .onChange(of: session.renaming) { _, id in if id != nil, folded { fold(false, tight: place.tight) } }
                .onChange(of: session.selected?.id) { _, id in if let id { reader.scrollTo(id) } }
            }
            if !folded {
                appearance.rule.frame(height: 1)
                overlay.padding(.leading, Style.edge).padding(.trailing, Style.edge - 3).disabled(session.selected?.locked != false)
            }
        }
        .frame(width: folded ? 80 : Self.width)
        .buttonStyle(.plain).font(.system(size: Style.body)).foregroundStyle(Color.restInk)
        .padding(1)
        .modifier(PanelSurface(kind: .masks))
        .contentShape(Rectangle())
        .onGeometryChange(for: CGSize.self) { $0.size } action: { size = $0 }
        .accessibilityElement(children: .contain).accessibilityLabel("Masks")
        .padding(.trailing, place.right).padding(.top, place.top)
        .frame(width: stage.width, height: stage.height, alignment: .topTrailing)
    }

    private func fold(_ on: Bool, tight: Bool) { if tight { opened = !on } else { folds = on } }

    private func bar(_ folded: Bool, tight: Bool) -> some View {
        HStack(spacing: 2) {
            if !folded {
                Text("Masks").font(.system(size: Style.heading, weight: .medium)).foregroundStyle(Color.ink)
                    .accessibilityAddTraits(.isHeader)
            }
            Spacer(minLength: 0)
            if !folded { create }
            Button { fold(!folded, tight: tight) } label: {
                Image(systemName: folded ? "chevron.left" : "chevron.right").font(.system(size: 10, weight: .medium))
            }.buttonStyle(MaskKeyStyle()).help(folded ? "Show the whole list" : "Fold into a strip of thumbnails")
                .accessibilityLabel(folded ? "Unfold Masks" : "Fold Masks")
        }
        .padding(.leading, Style.edge).padding(.trailing, 1).frame(height: Style.headerHeight)
        .contentShape(Rectangle())
        .gesture(DragGesture(minimumDistance: 2, coordinateSpace: .global)
            .onChanged { drag in
                let from = held ?? { let now = place(right, top); return CGPoint(x: now.right, y: now.top) }()
                held = from
                let next = place(from.x - drag.translation.width, from.y + drag.translation.height)
                (right, top) = (next.right, next.top)
            }
            .onEnded { _ in held = nil })
        .help("Drag to move. Release near a corner to snap it into place.")
    }

    /// Folded: enough to choose a mask and to hide it.
    private func strip(_ items: [MaskItem]) -> some View {
        VStack(spacing: 1) {
            ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                let on = session.selectedIndex == index
                HStack(spacing: 2) {
                    Button { session.select(mask: item.id) } label: { thumbnail(item, index) }
                        .help(item.name).accessibilityLabel(item.spoken(index, items.count)).accessibilityAddTraits(on ? .isSelected : [])
                    if !item.locked { eye(item, index) } else { Color.clear.frame(width: 24, height: 24) }
                }
                .frame(maxWidth: .infinity).frame(height: 36)
                .background(on ? appearance.rowFill : .clear, in: RoundedRectangle(cornerRadius: rowRadius))
            }
        }.padding(.horizontal, 4)
    }

    private func thumbnail(_ item: MaskItem, _ index: Int) -> some View {
        Group {
            if let frame = session.frame, let photo = session.photo, let record = photo.edits.masks, let shapes = session.shapes, !item.locked {
                MaskThumbnail(frame: frame, record: record, mask: index, guide: session.guide, shapes: shapes, digest: photo.digest)
            } else {
                Color.well.frame(width: 42, height: 28)
                    .overlay { Image(systemName: "lock.fill").font(.system(size: 11)).foregroundStyle(Color.restInk) }
            }
        }.clipShape(RoundedRectangle(cornerRadius: Style.radius)).opacity(item.enabled ? 1 : 0.4).contentShape(Rectangle())
    }

    private func eye(_ item: MaskItem, _ index: Int) -> some View {
        Button { session.send(.enable(mask: index)) } label: {
            Image(systemName: item.enabled ? "eye" : "eye.slash").font(.system(size: 12))
                .foregroundStyle(item.enabled ? appearance.caption : .ink)
        }.buttonStyle(MaskKeyStyle())
            .help(item.enabled ? "Hide the effect of this mask" : "Show the effect of this mask")
            .accessibilityLabel(item.enabled ? "Turn off \(item.name)" : "Turn on \(item.name)")
    }

    /// One key for every kind of mask, now and later.
    private var create: some View {
        Menu { shapes(nil) } label: { Image(systemName: "plus").font(.system(size: 13, weight: .medium)) }
            .menuStyle(.button).menuIndicator(.hidden)
            .buttonStyle(MaskKeyStyle(on: session.newBrush || session.pending.map { $0.part == nil } == true)).fixedSize()
            .help("New mask")
            .accessibilityRepresentation { Menu("New mask") { shapes(nil) } }
    }

    // MARK: List

    private func list(_ items: [MaskItem]) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                let on = session.selectedIndex == index
                VStack(alignment: .leading, spacing: 0) {
                    row(item, index, on: on)
                    if on, !item.locked { parts(item, index) }
                }
                .background(on ? appearance.rowFill.opacity(0.55) : .clear, in: RoundedRectangle(cornerRadius: rowRadius))
                .opacity(moving?.id == item.id ? 0.55 : 1)
                .overlay(alignment: .top) { if drop(items) == index { insertion } }
                .onGeometryChange(for: CGRect.self) { $0.frame(in: .named("masks")) } action: { rows[item.id] = $0 }
            }
            Color.clear.frame(height: 2).overlay(alignment: .top) { if drop(items) == items.count { insertion } }
        }
        .padding(.horizontal, -Style.bleed).coordinateSpace(name: "masks")
    }

    private var insertion: some View { Rectangle().fill(Color.ink).frame(height: 2).offset(y: -1) }

    /// The gap that a dragged row would go to, counted before it leaves its place.
    private func drop(_ items: [MaskItem]) -> Int? {
        guard let moving, let from = items.firstIndex(where: { $0.id == moving.id }) else { return nil }
        let gap = items.filter { (rows[$0.id]?.midY ?? 0) < moving.y }.count
        return gap == from || gap == from + 1 ? nil : gap
    }

    private func row(_ item: MaskItem, _ index: Int, on: Bool) -> some View {
        HStack(spacing: 2) {
            thumbnail(item, index).padding(.trailing, 6)
            if session.renaming == item.id {
                MaskNameField(name: item.name, request: session.nameField) { name in
                    guard session.renaming == item.id else { return }
                    session.renaming = nil
                    if let name, name != item.name { session.send(.rename(mask: index, name)) }
                }
            } else {
                VStack(alignment: .leading, spacing: 0) {
                    Text(item.name).lineLimit(1).truncationMode(.middle)
                        .foregroundStyle(!item.enabled ? appearance.caption : on ? .active : .restInk)
                    if item.locked { Text(item.lockedTitle).font(.system(size: Style.small)).foregroundStyle(appearance.caption) }
                }
                Spacer(minLength: 0)
            }
            if !item.locked {
                // The name needs the room. Other masks have Invert in their menu.
                if on || item.inverted {
                    Button { session.invert(index) } label: { MaskIcon(.invert(item.inverted)).foregroundStyle(item.inverted ? Color.ink : appearance.caption) }
                        .buttonStyle(MaskKeyStyle(size: 22)).help(item.inverted ? "Stop inverting this mask" : "Invert this mask")
                        .accessibilityLabel("Invert \(item.name)").accessibilityAddTraits(item.inverted ? .isSelected : [])
                }
                eye(item, index)
            }
            menu(item, index)
        }
        .padding(.leading, Style.bleed).frame(height: 36)
        .contentShape(Rectangle())
        .onTapGesture(count: 2) { if !item.locked { session.select(mask: item.id); session.renaming = item.id } }
        .simultaneousGesture(TapGesture().onEnded { session.select(mask: item.id) })
        .gesture(DragGesture(minimumDistance: 5, coordinateSpace: .named("masks"))
            .onChanged { moving = (item.id, $0.location.y) }
            .onEnded { _ in
                let items = session.items
                defer { moving = nil }
                if let gap = drop(items), let from = items.firstIndex(where: { $0.id == item.id }) {
                    session.send(.reorder(mask: from, to: gap > from ? gap - 1 : gap))
                }
            })
        .contextMenu { actions(item, index) }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(item.spoken(index, session.items.count))
        .accessibilityAddTraits(on ? .isSelected : [])
        .accessibilityAction { session.select(mask: item.id) }
        .help(item.locked ? "\(item.name) · \(item.lockedTitle)" : "\(item.name) · Double-click or press Return to rename. Drag, or ⌥↑ and ⌥↓, to reorder.")
    }

    private func menu(_ item: MaskItem, _ index: Int) -> some View {
        Menu { actions(item, index) } label: {
            Image(systemName: "ellipsis").font(.system(size: 12)).foregroundStyle(appearance.caption)
        }
            .menuStyle(.button).menuIndicator(.hidden).buttonStyle(MaskKeyStyle()).fixedSize()
            .help("More for \(item.name)")
            .accessibilityRepresentation { Menu("More for \(item.name)") { actions(item, index) } }
    }

    @ViewBuilder private func actions(_ item: MaskItem, _ index: Int) -> some View {
        if !item.locked {
            Button("Rename") { session.select(mask: item.id); session.renaming = item.id }
            Button(item.inverted ? "Stop Inverting" : "Invert") { session.invert(index) }
            Button("Duplicate") { session.send(.duplicate(mask: index)) }
            Button("Reset Sliders") { session.send(.reset(mask: index)) }
        }
        Button("Move Up") { session.send(.reorder(mask: index, to: index - 1)) }.disabled(index == 0)
        Button("Move Down") { session.send(.reorder(mask: index, to: index + 1)) }.disabled(index + 1 >= session.items.count)
        Divider()
        Button("Delete", role: .destructive) { session.send(.delete(mask: index)) }
    }

    // MARK: Gradients of one mask

    private func parts(_ item: MaskItem, _ mask: Int) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            // A single gradient is the mask itself.
            if item.parts.count > 1 {
                ForEach(Array(item.parts.enumerated()), id: \.element.id) { index, part in
                    partRow(item, part, mask, index)
                }
            }
            HStack(spacing: 2) {
                ForEach(MaskCombine.allCases, id: \.self) { combine in
                    Menu { shapes(combine) } label: {
                        HStack(spacing: 4) { MaskIcon(.combine(combine)); Text(combine.name) }.padding(.horizontal, 5)
                    }
                    .menuStyle(.button).menuIndicator(.hidden)
                    .buttonStyle(MaskKeyStyle(on: session.pending?.part == combine || session.brush.adding == combine, wide: true)).fixedSize()
                    .help(combine.help)
                    .accessibilityRepresentation { Menu("\(combine.name) a selection") { shapes(combine) } }
                }
            }.font(.system(size: Style.small)).padding(.horizontal, 2).padding(.vertical, 3)
        }.padding(.bottom, 2)
    }

    @ViewBuilder private func shapes(_ combine: MaskCombine?) -> some View {
        Button("Linear Gradient") { session.arm(radial: false, part: combine) }
        Button("Radial Gradient") { session.arm(radial: true, part: combine) }
        Button("Brush") { session.armBrush(part: combine) }
        Button("Subject") { session.selectSubject(part: combine) }
    }

    private func modes(_ part: MaskPart, _ mask: Int, _ index: Int) -> some View {
        ForEach(MaskCombine.allCases, id: \.self) { combine in
            Toggle(combine.name, isOn: Binding(get: { part.combine == combine }, set: { _ in
                session.send(.combine(mask: mask, part: index, combine))
            }))
        }
    }

    private func partRow(_ item: MaskItem, _ part: MaskPart, _ mask: Int, _ index: Int) -> some View {
        let on = session.selectedPartIndex == index
        let title = part.name.isEmpty ? part.gradient.map { $0.radial ? "Radial Gradient" : "Linear Gradient" } ?? (part.brush ? "Brush" : part.subject ? "Subject" : "Group") : part.name
        return HStack(spacing: 6) {
            Group {
                if index == 0 { Color.clear.frame(width: 20, height: 20) } else {
                    Menu { modes(part, mask, index) } label: { MaskIcon(.combine(part.combine)) }
                        .menuStyle(.button).menuIndicator(.hidden).buttonStyle(MaskKeyStyle(size: 20)).fixedSize()
                        .help("\(part.combine.name). Click to change")
                        .accessibilityRepresentation { Menu("\(part.combine.name), change how \(title) combines") { modes(part, mask, index) } }
                }
            }
            if part.brush || part.subject { Image(systemName: part.brush ? "paintbrush" : "person.crop.rectangle").frame(width: 16) }
            else { MaskIcon(part.gradient?.radial == true ? .radial : part.gradient == nil ? .group : .linear) }
            Text(title).lineLimit(1).truncationMode(.middle)
            Spacer(minLength: 0)
            Button { session.select(mask: item.id, part: part.id); session.send(.invertPart(mask: mask, part: index)) } label: {
                MaskIcon(.invert(part.invert))
            }.buttonStyle(MaskKeyStyle(on: part.invert, size: 22)).help("Invert this selection (’)")
                .accessibilityLabel("Invert \(title)").accessibilityAddTraits(part.invert ? .isSelected : [])
            Button { session.send(.deletePart(mask: mask, part: index)) } label: { Image(systemName: "xmark").font(.system(size: 9, weight: .medium)) }
                .buttonStyle(MaskKeyStyle(size: 22)).help("Delete this selection (Delete)").accessibilityLabel("Delete \(title)")
        }
        .foregroundStyle(on ? Color.active : appearance.caption)
        .padding(.leading, 22).frame(height: Style.row)
        .background(on ? appearance.rowFill : .clear, in: RoundedRectangle(cornerRadius: Style.radius))
        .contentShape(Rectangle()).onTapGesture { session.select(mask: item.id, part: part.id) }
        .accessibilityElement(children: .contain)
        .accessibilityLabel((index == 0 ? "" : part.combine.name + ", ") + title + (part.invert ? ", inverted" : ""))
        .accessibilityAddTraits(on ? .isSelected : []).accessibilityAction { session.select(mask: item.id, part: part.id) }
    }

    // MARK: Overlay and sliders

    private var overlay: some View {
        HStack(spacing: 4) {
            Toggle("Show Overlay", isOn: Binding(get: { session.overlayShown }, set: { _ in session.toggleOverlay() }))
                .toggleStyle(StudioToggleStyle()).fixedSize().help("Show what the mask covers (O)")
            Spacer(minLength: 0)
            // No colour beside the photo until it is needed.
            ForEach(session.overlayShown ? MaskSession.OverlayColour.allCases : [], id: \.self) { colour in
                let on = session.colour == colour
                Button { session.colour = colour } label: {
                    RoundedRectangle(cornerRadius: Style.radius).fill(colour.colour.opacity(on ? 1 : 0.55)).frame(width: 12, height: 12)
                        .padding(3).overlay { if on { RoundedRectangle(cornerRadius: Style.radius + 3).strokeBorder(Color.ink, lineWidth: 1) } }
                        .frame(height: 24).contentShape(Rectangle())
                }.help("\(colour.name) overlay (⇧O for the next colour)").accessibilityLabel("\(colour.name) overlay")
                    .accessibilityAddTraits(on ? .isSelected : [])
            }
        }.frame(height: Self.overlayHeight)
    }
}

private extension MaskItem {
    func spoken(_ index: Int, _ count: Int) -> String {
        var words = [name]
        if locked { words.append("\(lockedTitle), locked") }
        if !enabled { words.append("off") }
        if inverted { words.append("inverted") }
        return (words + ["\((index + 1).formatted()) of \(count.formatted())"]).joined(separator: ", ")
    }
}

private struct MaskNameField: View {
    let request: WorkspaceKeys.Typing?
    let done: (String?) -> Void
    @Environment(\.isEnabled) private var enabled
    @ViewState private var text: String
    @ViewState private var finished = false

    init(name: String, request: WorkspaceKeys.Typing?, done: @escaping (String?) -> Void) {
        self.request = request
        self.done = done
        _text = State(initialValue: name)
    }

    private func finish(_ name: String?) {
        guard !finished else { return }
        finished = true
        done(name)
    }

    var body: some View {
        // A click can start a brush stroke before SwiftUI sees the focus change.
        // Finish the rename while AppKit is still handing over the keyboard.
        OpeningField(text: $text, editing: .constant(false), placeholder: "Mask name", request: request,
                     submit: { finish(text) }, cancel: { finish(nil) }, endEditing: { finish($0) })
            .accessibilityLabel("Mask name")
            .onChange(of: enabled) { _, now in if !now { finish(text) } }
    }
}

private extension MaskCombine {
    var name: String {
        switch self {
        case .add: "Add"
        case .subtract: "Subtract"
        case .intersect: "Intersect"
        }
    }
    var help: String {
        switch self {
        case .add: "Extend the mask with another gradient"
        case .subtract: "Take a gradient out of the mask"
        case .intersect: "Keep only what the mask and a gradient share"
        }
    }
}
