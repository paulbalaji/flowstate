import Grain
import GrainZig
import SwiftUI

struct CompareView: View {
    @Environment(\.workspaceAppearance) private var appearance
    let lib: Library
    let session: Compare

    var body: some View {
        VStack(spacing: appearance.frame.gap) {
            GeometryReader { area in
                let count = session.state.count
                let columns = count == 3 || count > 4 ? 3 : 2
                let rows = (count + columns - 1) / columns
                let width = floor(area.size.width / CGFloat(columns))
                let height = floor(area.size.height / CGFloat(rows))
                // Keep each frame attached to its photo, even when it changes
                // places or moves in from just outside the comparison.
                ZStack(alignment: .topLeading) {
                    ForEach(session.upcoming, id: \.index) { pane in
                        let slot = (0..<count).first { session.pane($0).index == pane.index }
                        let i = slot ?? count
                        let photo = lib.photos[session.slots[pane.index]]
                        VStack(spacing: 0) {
                            let area = CGSize(width: max(0, width - 12), height: max(0, height - 36))
                            frame(photo, pane: pane, slot: slot)
                                .task(id: slot == nil ? nil : photo.focusFrame) {
                                    if slot != nil { await session.prepareArea(photo) }
                                }
                                .frame(width: area.width, height: area.height)
                                .overlay {
                                    // The caption says it to VoiceOver.
                                    CompareFlag(engine: lib.viewer, photo: photo, area: area,
                                                centre: session.state.zoom ? CGPoint(x: pane.x, y: pane.y) : nil).id(photo.id)
                                        .accessibilityHidden(true)
                                }
                            caption(photo, slot: i).frame(width: max(0, width - 12), height: 24)
                        }
                        .frame(width: width, height: height)
                        .overlay {
                            if i == session.state.active {
                                PhotoRim()
                            }
                        }
                        .position(x: (CGFloat(i % columns) + 0.5) * width,
                                  y: (CGFloat(i / columns) + 0.5) * height)
                        .opacity(slot == nil ? 0 : 1)
                        .allowsHitTesting(slot != nil)
                        // A preloaded pane has no accessible photo, caption or loading status.
                        .accessibilityElement(children: slot == nil ? .ignore : .contain)
                        .accessibilityHidden(slot == nil)
                    }
                }
                .frame(width: area.size.width, height: area.size.height, alignment: .topLeading)
                .clipped()
            }
            .padding(6)
            .modifier(PanelSurface(appearance: appearance, dark: .well, kind: .stage))
            toolbar.modifier(PanelSurface(appearance: appearance, dark: .clear))
        }
        .padding(appearance.frame.edge)
        .background(appearance == .dark ? Color.well : .clear)
    }

    private func frame(_ photo: Photo, pane: sg_compare_pane, slot: Int?) -> some View {
        let centre = Binding<CGPoint>(
            get: { CGPoint(x: pane.x, y: pane.y) },
            set: { point in
                guard let slot, session.pane(slot).index == pane.index else { return }
                let current = session.pane(slot)
                let jump = !session.state.zoom
                let delta = jump ? point : CGPoint(x: point.x - current.x, y: point.y - current.y)
                session.move(slot, by: delta, jump: jump, in: lib)
            })
        return FrameView(engine: lib.viewer, photo: photo, edge: 2048,
                         originalRevision: lib.revision(for: photo),
                         stepping: lib.stepping && lib.current == photo.id, openingIn: lib,
                         zoom: session.state.zoom ? 1 : 0, centre: centre,
                         toggleZoom: {
                             guard let slot, session.pane(slot).index == pane.index else { return }
                             session.focus(slot, in: lib)
                             session.zoom(!session.state.zoom, in: lib)
                         })
    }

    private func caption(_ photo: Photo, slot: Int) -> some View {
        let active = session.state.active == slot
        return Button {
            if slot < session.state.count { session.focus(slot, in: lib) }
        } label: {
            HStack(spacing: 7) {
                if slot == 0 {
                    Text("Select").font(.system(size: Style.body, weight: .medium))
                }
                Text(photo.name).font(.fileName(Style.body)).lineLimit(1).truncationMode(.middle)
                if photo.virtualCopy != nil { Text(photo.copyName ?? "Virtual copy").lineLimit(1) }
                Spacer(minLength: 0)
                Stars(count: photo.rating)
            }
            .font(.system(size: Style.small)).padding(.horizontal, 7)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .foregroundStyle(active ? Color.active : .restInk)
            .background(active ? Color.mount : .panel)
        }
        .buttonStyle(BareButtonStyle()).accessibilityAddTraits(active ? .isSelected : [])
        .accessibilityLabel((slot == 0 ? "Select · " : "") + photo.frameDescription(issue: lib.issue(for: photo), export: lib.exporting[photo.id]))
        .help("Select this photo (↑ or ↓)")
    }

    private var toolbar: some View {
        HStack(spacing: 4) {
            Button { lib.send(.grid) } label: { Glyph(.grid) }.help("Grid (G)").accessibilityLabel("Grid")
            Text("Compare").fontWeight(.medium).foregroundStyle(Color.active)
            if session.stack {
                Text("\(session.state.count) of \(session.slots.count) shots")
                if let choice = lib.stackChoice(session) {
                    Button(choice.label + "  ⌘Return") { lib.chooseFromStack(session) }
                        .buttonStyle(StudioButtonStyle(height: 23))
                        .disabled(lib.job != nil)
                        .fixedSize()
                        .help("Move the outlined photo to the top. Keep other picks and rated shots unchanged.")
                }
            } else if session.original.count > session.state.count {
                Text("\(session.state.count) of \(session.original.count) selected")
            }
            Spacer()
            Button { session.step(-1, in: lib) } label: { Image(systemName: "chevron.left") }
                .help("Previous photo (←)").accessibilityLabel("Previous photo")
            Button("Swap") { session.swap(in: lib) }
                .buttonStyle(ToolButtonStyle(word: true, width: 48))
                .help(session.state.active == 0 ? "Swap with the second photo (Return)" : "Swap with the outlined photo (Return)")
            Button { session.step(1, in: lib) } label: { Image(systemName: "chevron.right") }
                .help("Next photo (→)").accessibilityLabel("Next photo")
            Spacer()
            Button { session.state.locked.toggle() } label: {
                Image(systemName: session.state.locked ? "lock.fill" : "lock.open")
            }
            .buttonStyle(ToolButtonStyle(active: session.state.locked))
            .help(session.state.locked ? "Unlock to move one photo (K)" : "Lock to move photos together (K)")
            .accessibilityLabel("Lock position")
            Button("Fit") { session.state.zoom = false }
                .buttonStyle(ToolButtonStyle(active: !session.state.zoom, word: true))
            Button("100%") { session.zoom(true, in: lib) }
                .buttonStyle(ToolButtonStyle(active: session.state.zoom, word: true, width: 45))
                .help("Actual pixels (Z or Space)")
        }
        .buttonStyle(ToolButtonStyle()).font(.system(size: Style.body))
        .padding(.horizontal, 8).frame(height: 32)
    }
}

/// Compare draws its photos on a canvas, so the flag looks at the thumbnail.
private struct CompareFlag: View {
    let engine: Imaging
    let photo: Photo
    let area: CGSize
    /// Set at 100%.
    let centre: CGPoint?
    @Environment(\.displayScale) private var scale
    @ViewState private var tones: PhotoTones?
    @ViewState private var settled: CGPoint?

    @ViewBuilder var body: some View {
        let size = photo.shownSize, whole = centre == nil || size.width <= 0 || size.height <= 0
        let marks = PhotoMarks(photo, frame: area, symbol: 12, inset: 4, below: 0, surface: .well, fills: !whole)
        let pixels = WorkspaceLayout.viewport(photo: size, backing: CGSize(width: min(area.width * scale, size.width), height: min(area.height * scale, size.height)),
                                              centre: settled ?? centre ?? .zero, zoom: 1)
        // The whole pane, which is larger than a small photo.
        let pane = pixels.insetBy(dx: (pixels.width - area.width * scale) / 2, dy: (pixels.height - area.height * scale) / 2)
        PhotoFlag(photo: photo.id, flag: photo.flag, marks: marks, tones: tones ?? engine.cachedThumbnail(photo)?.tones,
                  part: whole ? nil : CGRect(x: pane.minX / size.width, y: pane.minY / size.height, width: pane.width / size.width, height: pane.height / size.height))
            .task(id: photo.edits) {
                if let preview = try? await engine.thumbnail(photo), !Task.isCancelled { tones = preview.tones }
            }
            // A flag that changed with everything passing under it would blink while the photo is dragged.
            .task(id: centre) {
                do { if settled != nil { try await Task.sleep(for: .milliseconds(150)) }; settled = centre } catch {}
            }
    }
}
