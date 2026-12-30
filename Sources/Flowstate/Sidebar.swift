import Grain
import SwiftUI

/// The left panel. Library finds photos, Develop only needs what changes the one on the canvas.
/// Every row and heading below stands on the grid in Style: `edge`, `indent`, `row` and `heading`.
struct Sidebar: View {
    @Bindable var lib: Library

    var body: some View {
        VStack(spacing: 0) {
            if !lib.develop, !lib.photos.isEmpty {
                StudioField("Search photos", text: $lib.filter.search)
                    .help("Search names, keywords, collections, cameras, lenses, dates and photographers")
                    .padding(.horizontal, Style.edge).padding(.bottom, Style.groupGap)
            }
            ScrollViewReader { scroll in
                ScrollView {
                    VStack(spacing: Style.groupGap) {
                        if lib.develop {
                            PresetPanel(lib: lib, scroll: scroll).disabled(lib.originalOffline)
                            SnapshotPanel(lib: lib)
                            EditHistory(lib: lib).disabled(lib.originalOffline)
                            CollectionPanel(lib: lib)
                        } else {
                            places
                            FolderPanel(lib: lib)
                            CollectionPanel(lib: lib)
                            if !lib.photos.isEmpty { FilterPanel(lib: lib) }
                        }
                    }.padding(.bottom, Style.groupGap)
                }.clipped()
            }
        }
    }

    /// The first group needs no heading. It is the whole project and what was flagged in it.
    private var places: some View {
        VStack(spacing: 0) {
            review("Review new photos", count: PhotoCount(urls: lib.newPhotos), action: lib.reviewNewPhotos)
            review("Possible moves", count: PhotoCount(lib.possibleMoves), action: lib.reviewMoves)
            place(.all)
            place(.picks)
            place(.rejects)
            place(.duplicates)
            if lib.tally[.updated, default: .zero].files > 0 { place(.updated) }
            if lib.tally[.rawReview, default: .zero].files > 0 { place(.rawReview) }
            if lib.unavailableCount.files > 0 || lib.scope == .unavailable {
                SidebarRow(title: Scope.unavailable.title, count: lib.unavailableCount, checking: lib.checkingOriginals,
                           symbol: "exclamationmark.triangle", tint: .warning, selected: lib.scope == .unavailable) { lib.scope = .unavailable }
                    .help("Offline means the original is missing. Unavailable also includes changed or unreadable originals and unfinished imports. Select photos and use File → Find Originals…")
            }
        }.padding(.horizontal, Style.edge)
    }

    private func place(_ scope: Scope) -> some View {
        // A smart collection looks through all photos too, so only one of the two may light up.
        SidebarRow(title: scope.title, count: lib.tally[scope, default: .zero], selected: lib.scope == scope && lib.smartCollection == nil) {
            if lib.smartCollection != nil { lib.clearFilters() }
            lib.scope = scope
        }
    }

    @ViewBuilder private func review(_ title: String, count: PhotoCount, action: @escaping () -> Void) -> some View {
        if count.files > 0 {
            SidebarRow(title: title, count: count, notice: true, action: action)
                .disabled(!lib.canUpdateOriginals || lib.scanningFolders)
        }
    }
}

/// A heading that folds with a click and stays that way. Its button waits for the pointer or the
/// keyboard, unless the group is empty and the button is all there is.
struct SidebarGroup<Actions: View, Content: View>: View {
    let title: String
    let empty: Bool
    @AppStorage private var open: Bool
    @ViewState private var hovering = false
    private let actions: (Bool) -> Actions
    private let content: Content

    init(_ title: String, empty: Bool = false, open: Bool = true, @ViewBuilder content: () -> Content,
         @ViewBuilder actions: @escaping (Bool) -> Actions) {
        self.title = title
        self.empty = empty
        _open = AppStorage(wrappedValue: open, "sidebar." + title)
        self.content = content()
        self.actions = actions
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 0) {
                Button { open.toggle() } label: {
                    HStack(spacing: 0) {
                        SectionTitle(title, quiet: empty)
                        Spacer(minLength: 0)
                        if !empty && Actions.self == EmptyView.self { DisclosureMark(open: open) }
                    }.frame(height: Style.headerHeight)
                }
                .buttonStyle(BareButtonStyle()).allowsHitTesting(!empty).focusable(!empty)
                .accessibilityLabel(title).accessibilityAddTraits(.isHeader).accessibilityValue(empty ? "Empty" : open ? "Open" : "Closed")
                // An empty section still reserves the chevron’s place beside its plus.
                actions(hovering || empty)
                    .padding(.trailing, empty ? DisclosureMark.width : 0)
                if !empty && Actions.self != EmptyView.self {
                    Button { open.toggle() } label: { DisclosureMark(open: open).frame(height: Style.headerHeight) }
                        .buttonStyle(BareButtonStyle()).focusable(false).accessibilityHidden(true)
                }
            }.contentShape(Rectangle()).onHover { hovering = $0 }
            if open && !empty { content }
        }.padding(.horizontal, Style.edge)
    }
}

extension SidebarGroup where Actions == EmptyView {
    init(_ title: String, empty: Bool = false, open: Bool = true, @ViewBuilder content: () -> Content) {
        self.init(title, empty: empty, open: open, content: content) { _ in EmptyView() }
    }
}

/// The one button a heading may have. Hidden means drawn clear: VoiceOver and Tab still find it,
/// and Tab makes it visible.
struct HeadingButtonStyle: ButtonStyle {
    let shown: Bool
    var symbol = true
    @Environment(\.isEnabled) private var enabled
    @Environment(\.isFocused) private var focused
    @ViewState private var hovering = false

    func makeBody(configuration: Configuration) -> some View {
        let visible = shown || focused
        configuration.label.font(.system(size: Style.body))
            .foregroundStyle(!visible ? Color.clear : !enabled ? .disabledInk : hovering ? .ink : .restInk)
            // Symbols carry room on their right that digits don't.
            .offset(x: symbol ? 1.5 : 0)
            .padding(.leading, 6).frame(minWidth: symbol ? 20 : nil, alignment: .trailing).frame(height: Style.headerHeight)
            .focusRing(focused && enabled).contentShape(Rectangle()).onHover { hovering = $0 }
    }
}

/// A plus in a heading that opens a short menu.
struct HeadingMenu<Items: View>: View {
    let title: String
    let shown: Bool
    var photo: Photo.ID? = nil
    @ViewBuilder let items: (_ close: @escaping () -> Void) -> Items
    @ViewState private var showing = false

    var body: some View {
        Button { showing = true } label: { Image(systemName: "plus") }
            .buttonStyle(HeadingButtonStyle(shown: shown || showing)).help(title).accessibilityLabel(title)
            .onChange(of: photo) { if showing { showing = false } }
            .popover(isPresented: $showing, arrowEdge: .bottom) {
                VStack(alignment: .leading, spacing: 0) { items { showing = false } }
                    .buttonStyle(StudioMenuRowStyle()).frame(width: 230).padding(.vertical, 4).modifier(PanelSurface(kind: .floating))
            }
    }
}

/// Every line in the left panel: a mark or a chevron, a name, and a number at the right edge.
struct SidebarRow: View {
    @Environment(\.workspaceAppearance) private var appearance
    let title: String
    /// Folders are file names, so I, l and 0 must differ.
    var folder = false
    var count: PhotoCount?
    var presets: Int?
    var checking = false
    /// A word before the number, such as Offline.
    var note = ""
    var symbol: String?
    var tint: Color?
    /// Nil when nothing is folded below this row.
    var open: Bool?
    /// Keeps a closed arrow out of sight until the pointer or the keyboard is on the row.
    var quiet = false
    var toggle: () -> Void = {}
    /// How far in this row starts, past the common indent.
    var inset: CGFloat = 0
    /// The keyboard is on the row as a whole, which then has the only ring.
    var ringed = false
    var selected = false
    var notice = false
    let action: () -> Void
    @Environment(\.isEnabled) private var enabled
    @ViewState private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Text(title).font(folder ? .fileName(Style.body) : .system(size: Style.body)).lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 0)
                if !note.isEmpty { Text(note).foregroundStyle(Color.warning).fixedSize() }
                if let number = count?.photos ?? presets {
                    Text(number.formatted() + (checking ? "…" : "")).font(.figures(Style.body)).fixedSize()
                        .foregroundStyle(!enabled ? Color.disabledInk : selected ? .active : appearance.caption)
                }
            }
            .padding(.leading, Style.indent + inset)
            .overlay(alignment: .leading) {
                if let symbol {
                    Image(systemName: symbol).font(.system(size: 9)).foregroundStyle(tint ?? appearance.caption)
                        .frame(width: Style.indent, alignment: .leading).padding(.leading, inset)
                }
            }
        }
        .buttonStyle(SidebarRowStyle(selected: selected, notice: notice, ringed: ringed))
        .accessibilityLabel(title)
        .accessibilityValue([count?.label ?? "", note, checking ? "checking originals" : ""].filter { !$0.isEmpty }.joined(separator: ", "))
        .overlay(alignment: .leading) {
            if let open {
                Button(action: toggle) {
                    Image(systemName: open ? "chevron.down" : "chevron.right").font(.system(size: 9, weight: .bold))
                }
                .buttonStyle(ChevronStyle(shown: !quiet || open || hovering, ringed: ringed)).padding(.leading, inset - Style.edge)
                .help((open ? "Close " : "Open ") + title).accessibilityLabel((open ? "Close " : "Open ") + title)
            }
        }
        .onHover { hovering = $0 }
    }
}

private struct ChevronStyle: ButtonStyle {
    let shown: Bool
    var ringed = false
    @Environment(\.isFocused) private var focused

    func makeBody(configuration: Configuration) -> some View {
        configuration.label.captionInk(shown || focused ? nil : .clear)
            .frame(width: Style.indent + Style.bleed, height: Style.row).focusRing(focused && !ringed)
            // The empty margin in front makes it easier to hit.
            .padding(.leading, Style.edge - Style.bleed).contentShape(Rectangle())
    }
}

struct SidebarRowStyle: ButtonStyle {
    var selected = false
    var notice = false
    var ringed = false
    @Environment(\.isEnabled) private var enabled
    @Environment(\.isFocused) private var focused
    @ViewState private var hovering = false

    func makeBody(configuration: Configuration) -> some View {
        SidebarRowBody(look: ControlLook(hovering: hovering, pressed: configuration.isPressed, focused: focused || ringed, enabled: enabled, active: selected),
                       notice: notice) { configuration.label }
            .onHover { hovering = $0 }
            .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

struct SidebarRowBody<Label: View>: View {
    let look: ControlLook
    var notice = false
    @ViewBuilder let label: Label

    var body: some View {
        label.font(.system(size: Style.body))
            .foregroundStyle(!look.enabled ? Color.disabledInk : look.active ? .active : look.hovering || notice ? .ink : .restInk)
            .frame(maxWidth: .infinity, alignment: .leading).frame(height: Style.row)
            // The highlight reaches past the text, so the text itself never moves off the grid.
            .padding(.horizontal, Style.bleed)
            .chip(look.active ? .selected : look.pressed ? .controlPressed : look.hovering && look.enabled || notice ? .control : .clear)
            .focusRing(look.focused && look.enabled)
            .contentShape(Rectangle())
            .padding(.horizontal, -Style.bleed)
    }
}

/// The last edits of this photo in this session.
private struct EditHistory: View {
    @Environment(\.workspaceAppearance) private var appearance
    let lib: Library

    var body: some View {
        if let photo = lib.active, let steps = lib.history(photo.id), !steps.isEmpty {
            SidebarGroup("History", open: false) {
                ForEach(steps.indices, id: \.self) { i in
                    Button { if lib.keepTool(), let photo = lib.active { lib.restoreStep(steps[i], on: photo) } } label: {
                        HStack {
                            Text("Step \(steps.count - i)")
                            Spacer()
                            Text("\(steps[i].exposure.formatted(.number.precision(.fractionLength(2)).sign(strategy: .always(includingZero: false)))) EV")
                                .font(.figures(Style.body)).foregroundStyle(appearance.caption)
                        }.padding(.leading, Style.indent)
                    }.buttonStyle(SidebarRowStyle()).help("Go back to this edit")
                }
            }
        }
    }
}
