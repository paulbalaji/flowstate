import SwiftUI
import Grain

private extension Profile {
    var tile: Profile {
        if let film { return .film(Film(film.key)) }
        return isMonochrome ? .mono : .colour
    }

    var summary: String {
        switch film?.key {
        case .n1: "Colour negative · Golden greens, warm skin"
        case .n6: "Colour negative · Warm skin, greens stay green"
        case .n8: "Colour negative · Strongest colour, black shadows"
        case .n9: "Colour negative · Full greens, deep shadows"
        case .c3: "Cinema film · Dimmer whites, quieter reds"
        case .s1: "Slide · Closest to your photo"
        case .s2: "Slide · Bright, full greens, deep shadows"
        case .s4: "Slide · Creamy whites, calmer reds"
        case .b1: "Black and white · Even greys, open shadows"
        case .b3: "Black and white · Bright whites, coarse grain"
        case .b2: "Black and white · Slightly blue, fine grain"
        case .b4: "Black and white · Cold blue, pale shadows"
        case nil: isMonochrome ? "Black and white without film (V)" : "Your photo without film"
        }
    }
}

struct FilmPanel: View {
    /// Lets a check count the pictures that the tiles ask for.
    static var asking: ((Photo) -> Void)?
    /// How long the tiles wait after an edit or another photo. Only a check changes it.
    static var rest = Duration.milliseconds(400)
    let lib: Library
    let photo: Photo
    let width: CGFloat
    @Binding var draft: Profile
    @ViewState private var showing = false
    @ViewState private var cursor = 0
    @ViewState private var pointed: Profile?
    @ViewState private var previewing = false
    /// Whether the panels are scrolled so that a tile can be seen.
    @ViewState private var inView = true
    /// The pictures of one photo, each with the edits it shows.
    @ViewState private var images: (photo: Photo.RenderID, tiles: [Profile: (image: CGImage, edits: Edits)])?
    @FocusState private var navigating: Bool

    private var expanded: Bool { lib.panels.open["Profiles"] ?? true }
    private var selected: Profile { photo.edits.profile.tile }
    private var tileWidth: CGFloat { max(1, floor((width - 24) / 5)) }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 7) {
                Text("Profile").accessibilityHidden(!expanded)
                    .foregroundStyle(selected == .colour ? Color.restInk : .active)
                    .frame(width: Style.axis - 7, alignment: .trailing)
                if expanded {
                    Text(draft.title).frame(maxWidth: .infinity, alignment: .leading)
                } else {
                    Button { open() } label: {
                        HStack {
                            Text(draft.title)
                            Image(systemName: "chevron.up.chevron.down").font(.system(size: 9, weight: .semibold))
                        }.frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                    }
                    .buttonStyle(BareButtonStyle())
                    .accessibilityLabel("Profile").accessibilityValue(draft.title)
                    .onKeyPress(keys: [.upArrow, .downArrow]) { _ in open(); return .handled }
                    .popover(isPresented: $showing, arrowEdge: .bottom) {
                        StudioPresentation { _ in
                            tiles.frame(width: width).padding(8).modifier(PanelSurface(kind: .floating))
                                .focusable().focusEffectDisabled().focused($navigating)
                                .onAppear { navigating = true }
                                .onKeyPress { key in move(key.key) }
                        }
                    }
                    Button { lib.monochrome() } label: { Text("B&W").padding(.horizontal, 6) }
                        .buttonStyle(ToolButtonStyle(active: draft.isMonochrome, word: true, width: nil, height: 20))
                        .help("Black and white (V)").accessibilityLabel("Black and white")
                }
                Button { lib.panels.open["Profiles"] = !expanded } label: {
                    Image(systemName: expanded ? "chevron.down" : "chevron.left")
                        .font(.system(size: 10, weight: .semibold)).frame(width: 30, height: 24).contentShape(Rectangle())
                }.buttonStyle(BareButtonStyle()).accessibilityLabel(expanded ? "Hide the profiles" : "Show the profiles")
                    .help(expanded ? "Hide the profiles" : "Show the profiles")
            }.frame(height: 24)
            if expanded { tiles }
            if let film = draft.film {
                VStack(spacing: 0) {
                    DevelopSlider(.filmStrength, value: slider(\.strength, film))
                    if film.key.supportsPush { DevelopSlider(.filmPush, value: slider(\.push, film)) }
                    DevelopSlider(.filmGrain, value: slider(\.grain, film))
                }.padding(.top, expanded ? 5 : 0)
                    .onAppear { FilmCache.showing(true) }
                    .onDisappear { FilmCache.showing(false) }
            }
        }
        .padding(.bottom, expanded || draft.film != nil ? 7 : 0)
        .onChange(of: photo.id) { showing = false; pointed = nil; endPreview() }
    }

    private func slider(_ key: WritableKeyPath<Film, Double>, _ start: Film) -> Binding<Double> {
        Binding(get: { (draft.film ?? start)[keyPath: key] }, set: { value in
            guard var film = draft.film, key != \.push || film.key.supportsPush else { return }
            film[keyPath: key] = value
            draft = .film(film)
        })
    }

    private func open() {
        cursor = Profile.allCases.firstIndex(of: selected) ?? 0
        showing = true
    }

    private func move(_ key: KeyEquivalent) -> KeyPress.Result {
        switch key {
        case .upArrow: cursor -= 5
        case .downArrow: cursor += 5
        case .leftArrow: cursor -= 1
        case .rightArrow: cursor += 1
        case .return, .space: choose(Profile.allCases[cursor]); return .handled
        case .escape: showing = false; return .handled
        default: return .ignored
        }
        cursor = min(Profile.allCases.count - 1, max(0, cursor))
        preview(Profile.allCases[cursor])
        return .handled
    }

    private func choose(_ option: Profile) {
        endPreview()
        showing = false
        guard let current = lib.active, current.id == photo.id, current.edits.profile.tile != option else { return }
        var edits = current.edits
        edits.profile = option
        lib.commit(current, edits, profileAction: .tile)
    }

    private func preview(_ option: Profile) {
        lib.preview(.profile(option))
        previewing = true
    }

    private func endPreview() {
        guard previewing else { return }
        previewing = false
        lib.endPreview()
    }

    // The tiles show the starting settings. Moving a film slider, selecting
    // a tile or a flag leaves the inputs to all fourteen pictures unchanged.
    // They start again when the original is back, or when they come into view.
    private struct Source: Equatable {
        let photo: Photo.RenderID
        let offline, inView: Bool
        var edits: Edits
    }

    private var source: Source {
        var source = Source(photo: photo.renderID, offline: lib.originalOffline, inView: inView, edits: photo.edits)
        source.edits.profile = .colour
        return source
    }

    private var working: Bool { lib.drafting || lib.holdingDrag || lib.masking && lib.masks.sliding }

    private var tiles: some View {
        // Spread the fractional remainder between pictures so both
        // outside edges follow the inspector when a scroll bar appears.
        let remainder = max(0, width - 24 - 5 * tileWidth)
        let column = GridItem(.fixed(tileWidth + 6), spacing: remainder / 4)
        return LazyVGrid(columns: Array(repeating: column, count: 5), alignment: .leading, spacing: 1) {
            ForEach(Profile.allCases.indices, id: \.self) { index in
                tile(Profile.allCases[index], index)
            }
        }
        .padding(.horizontal, -3)
        .onGeometryChange(for: Bool.self) { tiles in
            tiles.bounds(of: .scrollView).map { $0.intersects(CGRect(origin: .zero, size: tiles.size)) } ?? true
        } action: { inView = $0 }
        .onAppear { FilmCache.showing(true) }
        .onDisappear { FilmCache.showing(false); pointed = nil; images = nil; endPreview() }
        .task(id: pointed) {
            guard let pointed else { endPreview(); return }
            if !previewing {
                do { try await Task.sleep(for: .milliseconds(120)) } catch { return }
            }
            if !Task.isCancelled { preview(pointed) }
        }
        .task(id: source) {
            let source = source
            guard !source.offline, source.inView else { return }
            // Opening the panel draws the tiles at once. Later they wait until
            // the photo is drawn and nobody has done anything for a moment.
            var rested = images == nil
            if images?.photo != source.photo { images = (source.photo, [:]) }
            var drawn = images?.tiles ?? [:]
            for option in Profile.allCases where drawn[option]?.edits != source.edits {
                while !rested || working || lib.developSurface?.rests(on: photo) != true {
                    do { try await Task.sleep(for: Self.rest) } catch { return }
                    rested = true
                }
                var candidate = photo
                candidate.edits.profile = option
                // Grain is too fine to see in a tile, but more work than all the rest.
                candidate.edits.finishing?.grain = 0
                if case .film(var film) = option {
                    film.grain = 0
                    candidate.edits.profile = .film(film)
                }
                Self.asking?(candidate)
                let picture = try? await lib.viewer.preview(candidate, edge: 256)
                guard !Task.isCancelled else { return }
                if let picture { drawn[option] = (picture, source.edits) }
            }
            // All at once. Until then the tiles keep the pictures from before the edit.
            images?.tiles = drawn
        }
    }

    private func tile(_ option: Profile, _ index: Int) -> some View {
        let chosen = selected == option
        let hover = pointed == option || showing && cursor == index
        let width = tileWidth, height = floor(width / 1.5)
        let help = option.summary + (lib.autoSync && lib.selectionCount.photos > 1 ? "\nChanges all \(lib.selectionCount.photos) selected photos" : "")
        return Button { choose(option) } label: {
            VStack(spacing: 0) {
                Color.well.frame(width: width, height: height)
                    .overlay {
                        if images?.photo == photo.renderID, let image = images?.tiles[option]?.image {
                            Image(decorative: image, scale: 1).resizable().scaledToFill()
                        }
                    }.clipped().clipShape(RoundedRectangle(cornerRadius: Style.radius))
                Text(option == .mono ? "Mono" : option.title)
                    .font(.system(size: width < 50 ? 10 : 11)).tracking(width < 50 ? -0.15 : 0)
                    .foregroundStyle(chosen || hover ? Color.active : .ink)
                    .lineLimit(1).frame(width: width, height: 18, alignment: .leading)
            }
            .padding([.leading, .top, .trailing], 3)
            .background(chosen ? Color.mount : hover ? Color.controlHover : .clear, in: RoundedRectangle(cornerRadius: Style.radius + 1))
            .overlay { if chosen { RoundedRectangle(cornerRadius: Style.radius + 1).strokeBorder(Color.activeFill, lineWidth: 1.5) } }
            .contentShape(Rectangle())
        }
        .buttonStyle(BareButtonStyle())
        .accessibilityLabel(option.title).accessibilityHint(help)
        .accessibilityAddTraits(chosen ? .isSelected : [])
        .help(help)
        .onHover { inside in
            if inside { pointed = option; cursor = index }
            else if pointed == option { pointed = nil }
        }
    }
}
