import Grain
import SwiftUI

/// The window for Merge to Double Exposure, sized by the frame.
struct DoubleSheet: View {
    let lib: Library
    let session: DoubleSession
    @Environment(\.displayScale) private var scale

    var body: some View {
        GeometryReader { space in
            let frame = session.size(session.frame), pixels = "\(Int(frame.width).formatted()) × \(Int(frame.height).formatted())"
            let kinds = DoubleExposure.Kind.allCases.map { Self.width($0.rawValue, .systemFont(ofSize: Style.heading, weight: .medium)) + 16 }.max() ?? 0
            let beside = max(Self.small(frame).width + kinds, Self.small(session.size(session.second)).width + Self.width(pixels, .figures(Style.body)))
            let partners = session.partners, layout = DoubleExposure.layout(space.size, frame: frame, beside: beside, partners: partners.count > 1)
            let picture = CGSize(width: layout.picture_width, height: layout.picture_height)
            VStack(spacing: Style.margin) {
                pairing(pixels).frame(height: 40)
                DoublePicture(session: session, size: picture)
                    .frame(width: layout.width, height: picture.height).photoWell()
                lastRow(partners, width: layout.width).frame(height: layout.last_row)
            }
            .frame(width: layout.width).padding(Style.margin)
            .font(.system(size: Style.body)).foregroundStyle(Color.ink).buttonStyle(StudioButtonStyle())
            // As large as the photo allows, where other dialogues stop at a width.
            .modifier(PanelSurface(kind: .dialogue))
            .accessibilityElement(children: .contain).accessibilityIdentifier("dialogue")
            .frame(maxWidth: .infinity, maxHeight: .infinity).padding(.top, 32)
            .onChange(of: Int((max(picture.width, picture.height) * scale).rounded()), initial: true) { session.edge = $1 }
        }
    }

    // MARK: Which photos and how much of each

    private func pairing(_ pixels: String) -> some View {
        ZStack {
            VStack(alignment: .leading, spacing: 0) {
                ForEach(DoubleExposure.Kind.allCases, id: \.self) { kind in KindButton(kind: kind, chosen: session.kind == kind) { session.kind = kind } }
            }.frame(maxWidth: .infinity, alignment: .leading)
            HStack(spacing: 10) {
                DoubleThumbnail(lib: lib, photo: session.frame).frame(width: 60, height: 40, alignment: .trailing)
                    .help("\(session.frame.name)\nGives the frame")
                VStack(spacing: 0) {
                    ShareRail(session: session).frame(width: 140, height: 20)
                    HStack(spacing: 0) {
                        Text("\(Int(session.share))").frame(width: 20, alignment: .leading)
                        Spacer(minLength: 0)
                        SwapButton(action: session.swap)
                        Spacer(minLength: 0)
                        Text("\(100 - Int(session.share))").frame(width: 20, alignment: .trailing)
                    }
                    .font(.figures(Style.body)).foregroundStyle(Color.active).frame(height: 20)
                }.frame(width: 140)
                DoubleThumbnail(lib: lib, photo: session.second).frame(width: 60, height: 40, alignment: .leading)
                    .help("\(session.second.name)\nLies over it")
            }
            Text(pixels).font(.figures(Style.body)).foregroundStyle(Color.quietInk).fixedSize()
                .frame(maxWidth: .infinity, alignment: .trailing)
        }
    }

    // MARK: The other photos, and what to do with these two

    private func lastRow(_ partners: [Photo], width: CGFloat) -> some View {
        let name = session.second.url.deletingPathExtension().lastPathComponent
        let font = NSFont.systemFont(ofSize: Style.body), stem = min(160, Self.width(name, font))
        let hint = Self.width("Drag to move ", font) + stem + Self.width(", scroll to size it", font)
        let finish = session.editing == nil ? "Merge" : "Update"
        let buttons = Self.width("Cancel", font) + Self.width(finish, .systemFont(ofSize: Style.body, weight: .medium)) + 44 + 8
        let row = partners.count > 1 ? partners.reduce(-8) { $0 + 8 + Self.partner(session.size($1)).width } : 0
        return HStack(spacing: 0) {
            if partners.count > 1 { strip(partners) }
            Spacer(minLength: Style.margin)
            if !session.place.fills {
                Button("Fill Frame", action: session.fill).help("Centre \(name) and fill the frame again").padding(.trailing, Style.margin)
            } else if row + 24 + hint + Style.margin + buttons <= width {
                HStack(spacing: 0) {
                    Text("Drag to move ")
                    Text(name).truncationMode(.middle).frame(width: stem)
                    Text(", scroll to size it")
                }.lineLimit(1).fixedSize().foregroundStyle(Color.quietInk).padding(.trailing, Style.margin)
                    .accessibilityElement(children: .ignore).accessibilityLabel("Drag to move \(name), scroll to size it")
            }
            Button("Cancel", action: lib.cancelPresentation).keyboardShortcut(.cancelAction).help("Close and write nothing (Esc)")
            Button(finish) {
                guard let exposure = session.exposure else { return }
                if let photo = session.editing { lib.update(photo, with: exposure) } else { lib.merge(exposure) }
            }
                .buttonStyle(StudioButtonStyle(primary: true)).keyboardShortcut(.defaultAction).padding(.leading, 8)
                .disabled(!session.ready || lib.job != nil)
                .help(lib.projectWait ?? session.editing.map { "Write \($0.name) again (Return)" } ?? "Make one photo of the two (Return)")
        }.fixedSize(horizontal: false, vertical: true)
    }

    private func strip(_ partners: [Photo]) -> some View {
        ScrollViewReader { reader in
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(spacing: 8) {
                    ForEach(partners) { photo in
                        PartnerButton(lib: lib, photo: photo, size: Self.partner(session.size(photo)), chosen: photo.id == session.second.id) { session.choose(photo) }
                            .id(photo.id)
                    }
                }
            }
            .scrollBounceBehavior(.basedOnSize).frame(height: 32)
            .onChange(of: session.second.id, initial: true) { reader.scrollTo($1) }
        }
    }

    // MARK: Sizes

    static func width(_ text: String, _ font: NSFont) -> CGFloat { (text as NSString).size(withAttributes: [.font: font]).width.rounded(.up) }
    static func small(_ size: CGSize) -> CGSize { fitted(size, 60, 40) }
    static func partner(_ size: CGSize) -> CGSize { fitted(size, 48, 32) }
    private static func fitted(_ size: CGSize, _ width: CGFloat, _ height: CGFloat) -> CGSize {
        let scale = min(width / size.width, height / size.height)
        return CGSize(width: max(1, size.width * scale), height: max(1, size.height * scale))
    }
}

/// The picture. A drag moves the second photo, a scroll or pinch sizes it.
private struct DoublePicture: View {
    let session: DoubleSession
    let size: CGSize

    var body: some View {
        let name = session.second.url.deletingPathExtension().lastPathComponent
        ZStack {
            if session.problem.isEmpty, let (image, second, _) = session.shown {
                Image(image, scale: 1, label: Text(session.kind == .double ? "Preview of the double exposure" : "Preview of the sandwich")).resizable().frame(width: size.width, height: size.height)
                    .overlay { edge(second).opacity(session.outlined ? 1 : 0).animation(session.outlined ? nil : .linear(duration: 0.25), value: session.outlined) }
                    .clipped()
                    .hold(.openHand, dragging: .closedHand, help: "Drag to move \(name), scroll to size it\nDouble-click to fill the frame") {
                        session.move($0, picture: size)
                    } ended: { if $0.double { session.fill() } } sized: { factor, point in
                        session.zoom(factor, around: CGPoint(x: point.x / size.width - 0.5, y: point.y / size.height - 0.5))
                    } reset: { session.release() }
            } else if session.problem.isEmpty {
                ProgressView().controlSize(.small)
            } else {
                Text(session.problem).multilineTextAlignment(.center).padding(Style.margin)
            }
        }.frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    /// Where the second photo ends.
    private func edge(_ second: CGRect) -> some View {
        Rectangle().stroke(.white.opacity(0.55), lineWidth: 1)
            .frame(width: second.width * size.width + 1, height: second.height * size.height + 1)
            .position(x: second.midX * size.width, y: second.midY * size.height).allowsHitTesting(false)
    }
}

private struct ShareRail: View {
    let session: DoubleSession
    @ViewState private var hovering = false

    var body: some View {
        let scale = DoubleSession.scale
        SliderRail(position: scale.layout(100 - session.share, width: 140).centre, neutral: scale.layout(scale.neutral, width: 140).centre,
                   edited: session.share != DoubleSession.start, look: ControlLook(hovering: hovering, pressed: session.held))
            .hold(.resizeLeftRight, help: "How much of each photo\nDouble-click for 70 to 30") { session.slide($0, width: 140) } ended: {
                if $0.double { session.setShare(scale.neutral) }
            } reset: { session.release() }
            .onHover { hovering = $0 }
            .accessibilityRepresentation {
                Slider(value: Binding(get: { session.share }, set: { session.setShare(100 - $0) }), in: 10...90) { Text("How much of the first photo") }
                    .accessibilityValue("\(Int(session.share)) percent")
            }
    }
}

/// One of the two lines that are the window's title.
private struct KindButton: View {
    let kind: DoubleExposure.Kind
    let chosen: Bool
    let action: () -> Void
    @ViewState private var hovering = false

    var body: some View {
        Button(action: action) {
            Text(kind.rawValue).font(.system(size: Style.heading, weight: .medium)).foregroundStyle(chosen ? Color.active : hovering ? .ink : .quietInk)
                .frame(height: 20).padding(.horizontal, 8).chip(chosen ? .selected : .clear)
        }
        .buttonStyle(BareButtonStyle()).onHover { hovering = $0 }
        .help(kind == .double ? "Two photos on one frame. Light adds up, so bright parts show" : "Two negatives in one enlarger. Light multiplies, so dark parts stay")
        .accessibilityAddTraits(chosen ? .isSelected : [])
    }
}

private struct SwapButton: View {
    let action: () -> Void
    @ViewState private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 5) {
                Image(systemName: "arrow.left.arrow.right").font(.system(size: Style.small, weight: .medium)).foregroundStyle(hovering ? Color.ink : .quietInk)
                Text("Swap").font(.system(size: Style.body))
            }.padding(.horizontal, 7)
        }
        .buttonStyle(ToolButtonStyle(word: true, width: nil, height: 20)).onHover { hovering = $0 }
        .help("Swap the two photos (X)\nThe other one gives the frame and takes the larger or smaller part")
    }
}

private struct PartnerButton: View {
    let lib: Library
    let photo: Photo
    let size: CGSize
    let chosen: Bool
    let action: () -> Void
    @ViewState private var hovering = false

    var body: some View {
        Button(action: action) {
            DoubleThumbnail(lib: lib, photo: photo).frame(width: size.width, height: size.height).brightness(hovering ? 0.06 : 0)
                .overlay {
                    // Inside the picture, so that the row starts and ends with the one above.
                    if chosen {
                        Rectangle().strokeBorder(Color.well.opacity(0.75), lineWidth: 3)
                        Rectangle().strokeBorder(Color.active, lineWidth: 2)
                    }
                }.frame(height: 32)
        }
        .buttonStyle(BareButtonStyle()).onHover { hovering = $0 }
        .help("\(photo.name)\nStep with ← and →")
        .accessibilityLabel(photo.name).accessibilityAddTraits(chosen ? .isSelected : [])
    }
}

/// The photo as its light starts: without edits, the way up that it was given.
private struct DoubleThumbnail: View {
    let lib: Library
    let photo: Photo
    @ViewState private var shown: (id: Photo.ID, image: CGImage)?

    var body: some View {
        ZStack {
            if let shown, shown.id == photo.id { Image(decorative: shown.image, scale: 1).resizable().scaledToFit() } else { Color.control }
        }.task(id: photo.id) {
            if shown?.id != photo.id, let image = await lib.viewer.unedited(photo, edge: 128) { shown = (photo.id, image) }
        }
    }
}
