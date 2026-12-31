import Grain
import SwiftUI

/// Stays above the inspector's scroll view, including while editing the last slider.
struct MaskStrip: View {
    let appearance: WorkspaceAppearance
    let session: MaskSession
    @ViewState private var moving: (id: String, to: Int)?
    private static let page = 6
    @ViewState private var first = 0

    var body: some View {
        let items = session.items
        if let index = session.selectedIndex {
            // Keep the other thumbnails still until the selection crosses an edge.
            let lastStart = max(0, items.count - Self.page)
            let start = min(lastStart, index, max(first, index + 1 - Self.page))
            HStack(spacing: 6) {
                GeometryReader { space in
                    let width = max(8, min(48, floor((space.size.width + 2) / CGFloat(min(items.count, Self.page))) - 2))
                    HStack(spacing: 2) {
                        ForEach(Array(items.enumerated().dropFirst(start).prefix(Self.page)), id: \.element.id) { i, item in
                            tile(item, i, items.count, width, selected: index == i)
                        }
                    }
                }.frame(height: 34)
                create
            }.frame(height: 44)
            .onChange(of: start, initial: true) { first = start }
            .buttonStyle(.plain).font(.system(size: Style.body)).foregroundStyle(Color.restInk)
            .accessibilityElement(children: .contain).accessibilityLabel("Masks")
            .onDisappear { session.hovered = nil }
        }
    }

    private func tile(_ item: MaskItem, _ index: Int, _ count: Int, _ width: CGFloat, selected: Bool) -> some View {
        Button { session.select(mask: item.id) } label: {
            thumbnail(item, index)
                .frame(width: width - 6, height: 28)
                .clipShape(RoundedRectangle(cornerRadius: Style.radius))
                .opacity(item.enabled ? 1 : 0.35)
                .padding(3)
                .overlay {
                    RoundedRectangle(cornerRadius: Style.radius + 3)
                        .strokeBorder(selected ? Color.active : session.hovered == item.id ? .restInk : .clear, lineWidth: 1.5)
                }
                .contentShape(Rectangle())
        }
        .accessibilityLabel(item.spoken(index, count))
        .accessibilityAddTraits(selected ? .isSelected : [])
        .onHover { inside in
            if inside { session.hovered = item.id }
            else if session.hovered == item.id { session.hovered = nil }
        }
        .onDisappear { if session.hovered == item.id { session.hovered = nil } }
        .contextMenu { actions(item, index) }
        .simultaneousGesture(DragGesture(minimumDistance: 5)
            .onChanged { drag in
                let steps = Int((drag.translation.width / (width + 2)).rounded())
                moving = (item.id, min(count - 1, max(0, index + steps)))
            }
            .onEnded { _ in
                defer { moving = nil }
                guard let moving, moving.id == item.id, moving.to != index else { return }
                session.send(.reorder(mask: index, to: moving.to))
            })
        .overlay {
            if let moving, moving.to == index, moving.id != item.id,
               let from = session.items.firstIndex(where: { $0.id == moving.id }) {
                Rectangle().fill(Color.active).frame(width: 2).offset(x: (from < index ? 1 : -1) * (width / 2 + 1))
            }
        }
    }

    @ViewBuilder private func thumbnail(_ item: MaskItem, _ index: Int) -> some View {
        if item.locked {
            Color.well.overlay { Image(systemName: "lock.fill").font(.system(size: 11)) }
        } else if let frame = session.frame, let photo = session.photo, let record = photo.edits.masks, let shapes = session.shapes {
            MaskThumbnail(frame: frame, record: record, mask: index, guide: session.guide, shapes: shapes, digest: photo.digest)
        } else { Color.well }
    }

    @ViewBuilder var nameRow: some View {
        if let index = session.selectedIndex {
            title(session.items[index], index, session.items.count)
                .buttonStyle(.plain).font(.system(size: Style.body)).foregroundStyle(Color.restInk)
        }
    }

    private func title(_ item: MaskItem, _ index: Int, _ count: Int) -> some View {
        HStack(spacing: 2) {
            if !item.locked { eye(item, index) }
            if session.renaming == item.id {
                MaskNameField(name: item.name, request: session.nameField) { name in
                    guard session.renaming == item.id else { return }
                    session.renaming = nil
                    if let name, name != item.name { session.send(.rename(mask: index, name)) }
                }.id(item.id)
            } else {
                Text(item.name).font(.system(size: Style.heading, weight: .medium))
                    .lineLimit(1).truncationMode(.middle).foregroundStyle(item.enabled ? Color.ink : appearance.caption)
                    .accessibilityAddTraits(.isHeader)
                    .onTapGesture(count: 2) { if !item.locked { session.renaming = item.id } }
                    .help(item.locked ? item.lockedTitle : "\(item.name) · Double-click or press Return to rename")
                Spacer(minLength: 0)
                if count > Self.page {
                    pageButton(index, count, forward: false)
                    Text("\(index + 1) / \(count)").font(.system(size: Style.small)).monospacedDigit().fixedSize()
                    pageButton(index, count, forward: true)
                }
            }
            if !item.locked {
                Button { session.invert(index) } label: { MaskIcon(.invert(item.inverted)).foregroundStyle(item.inverted ? Color.ink : appearance.caption) }
                    .buttonStyle(MaskKeyStyle(size: 22)).help(item.inverted ? "Stop inverting this mask" : "Invert this mask")
                    .accessibilityLabel("Invert \(item.name)").accessibilityAddTraits(item.inverted ? .isSelected : [])
            }
            menu(item, index)
        }.frame(height: Style.headerHeight)
    }

    private func pageButton(_ index: Int, _ count: Int, forward: Bool) -> some View {
        let step = forward ? 1 : -1
        let name = forward ? "Next masks" : "Previous masks"
        return Button {
            guard let current = session.selectedIndex else { return }
            if let item = session.items[safe: current + step] { session.select(mask: item.id) }
        } label: {
            Image(systemName: forward ? "chevron.right" : "chevron.left").font(.system(size: 10, weight: .medium))
        }
        .buttonStyle(MaskKeyStyle(size: 20)).buttonRepeatBehavior(.enabled)
        .disabled(forward ? index + 1 >= count : index == 0)
        .accessibilityLabel(Text(name)).help("\(name) · Hold to keep scrolling")
    }

    private func eye(_ item: MaskItem, _ index: Int) -> some View {
        Button { session.send(.enable(mask: index)) } label: {
            Image(systemName: item.enabled ? "eye" : "eye.slash").font(.system(size: 12))
                .foregroundStyle(item.enabled ? appearance.caption : .ink)
        }.buttonStyle(MaskKeyStyle())
            .help(item.enabled ? "Hide the effect of this mask" : "Show the effect of this mask")
            .accessibilityLabel(item.enabled ? "Turn off \(item.name)" : "Turn on \(item.name)")
    }

    private var create: some View {
        Menu { MaskShapes(session: session, combine: nil) } label: {
            Image(systemName: "plus").font(.system(size: 16, weight: .semibold))
                .foregroundStyle(Color.active).frame(width: 28, height: 28)
                .chip(appearance.rowFill)
        }
        .menuStyle(.button).menuIndicator(.hidden)
        .buttonStyle(MaskKeyStyle(on: session.newBrush || session.pending.map { $0.part == nil } == true)).fixedSize()
        .help("New mask")
        .accessibilityRepresentation {
            Menu { MaskShapes(session: session, combine: nil) } label: { Text("New mask").accessibilityIdentifier("maskMenuTitle") }
        }
    }

    private func menu(_ item: MaskItem, _ index: Int) -> some View {
        Menu { actions(item, index) } label: {
            Image(systemName: "ellipsis").font(.system(size: 12)).foregroundStyle(appearance.caption)
        }
            .menuStyle(.button).menuIndicator(.hidden).buttonStyle(MaskKeyStyle()).fixedSize()
            .help("More for \(item.name)")
            .accessibilityRepresentation {
                Menu { actions(item, index) } label: { Text("More for \(item.name)").accessibilityIdentifier("maskMenuTitle") }
            }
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

struct MaskShapes: View {
    let session: MaskSession
    let combine: MaskCombine?

    var body: some View {
        Button("Linear Gradient") { session.arm(radial: false, part: combine) }
        Button("Radial Gradient") { session.arm(radial: true, part: combine) }
        Button("Brush") { session.armBrush(part: combine) }
        Button("Subject") { session.selectSubject(part: combine) }
    }
}
