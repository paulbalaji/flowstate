import AppKit
import Grain
import SwiftUI

/// The views of a project, in the order of a shoot.
enum Page: String, CaseIterable {
    case importing = "Import", library = "Library", develop = "Develop", export = "Export"

    var help: String {
        switch self {
        case .importing: "Import (⇧⌘I)"
        case .library: "Grid (G)"
        case .develop: "Develop (D)"
        case .export: "Export (⇧⌘E)"
        }
    }
}

extension Library {
    var page: Page {
        switch sheet {
        case .ingest: .importing
        case .export: .export
        default: develop ? .develop : .library
        }
    }

    func canShow(_ page: Page) -> Bool {
        // Any other dialogue has to be answered first.
        guard !asking, sheet == nil || sheet == .ingest || sheet == .export else { return false }
        return switch page {
        case .library: true
        case .develop: current != nil
        case .export: current != nil || exportProgress != nil || exportSummary != nil
        case .importing: job == nil
        }
    }

    /// How much of an export is done, from 0 to 1.
    var exportProgress: Double? {
        guard job != nil, let work = unfinished, work.kind == .exporting, work.total.files > 0 else { return nil }
        return Double(work.total.files - work.left) / Double(work.total.files)
    }

    func show(_ page: Page) {
        guard canShow(page) else { return }
        switch page {
        case .importing: if sheet != .ingest { sheet = .ingest }
        case .export: if sheet != .export { sheet = .export }
        case .library, .develop:
            let develop = page == .develop
            if sheet != nil {
                sheet = nil
                // Back to the photo or grid that Import or Export was opened from.
                if self.develop == develop { return }
            }
            send(develop ? .develop : .grid)
            keyboard.photoAsked += 1
        }
    }
}

/// The window: the bar and what is below it. That learns whether Tab put the keyboard in the bar.
struct BelowTopBar<Content: View>: View {
    let projects: Projects
    /// Neither a project nor the list of them is on screen.
    var empty = false
    @ViewBuilder let content: (_ onBar: Bool) -> Content
    @FocusState private var onBar: Bool
    @ViewState private var still = WorkspaceStill()
    @Environment(\.workspaceAppearance) private var appearance

    var body: some View {
        GeometryReader { area in
            VStack(spacing: 0) {
                TopBar(projects: projects, width: area.size.width, reserved: area.safeAreaInsets.top, empty: empty)
                    .focused($onBar).focusSection()
                    // A scroll view below reaches into the title bar and would take its clicks.
                    .zIndex(1)
                content(onBar).frame(maxWidth: .infinity, maxHeight: .infinity)
            }.ignoresSafeArea(edges: .top)
        }
        .backgroundPreferenceValue(PanelSource.self) { source in
            WorkspaceLight(projects: projects, appearance: appearance, source: source, still: still).id(appearance)
        }
        .environment(still)
    }
}

/// The project, the wordmark and the views, in the row of the window's own buttons.
struct TopBar: View {
    let projects: Projects
    let width: CGFloat
    /// What macOS keeps free for the window's buttons. Nothing in full screen.
    let reserved: CGFloat
    let empty: Bool
    @Environment(\.controlActiveState) private var window

    /// As high as the title bar of this version of macOS, which centres its buttons in it.
    static let height = NSWindow.frameRect(forContentRect: .zero, styleMask: .titled).height
    /// Where the window's buttons end. Also kept in full screen, where they come down with the menu bar.
    static let inset: CGFloat = 83

    @Environment(\.workspaceAppearance) private var appearance
    private var onWall: Bool { projects.showsWall }
    private var onlyPhoto: Bool {
        guard !empty, !onWall, let library = projects.library else { return false }
        return library.workspace.full && library.comparison == nil && library.presetTrial == nil && library.page != .importing && library.page != .export
    }

    var body: some View {
        if onlyPhoto { WindowGrip().modifier(PanelSurface(appearance: appearance, dark: .black, kind: .bar)).frame(height: reserved) } else { bar }
    }

    private var bar: some View {
        HStack(spacing: 0) {
            if !empty, projects.library != nil {
                project.frame(maxWidth: WorkspaceLayout(size: CGSize(width: width, height: 0), leftVisible: false, rightVisible: false).project,
                              alignment: .leading)
            }
            Spacer(minLength: 0)
            if !empty, !onWall, let library = projects.library {
                ForEach(Page.allCases, id: \.self) { page in
                    Button { library.show(page) } label: { Text(page.rawValue).font(.system(size: Style.heading, weight: .medium)) }
                        .buttonStyle(TopBarStyle(active: library.page == page, progress: page == .export ? library.exportProgress : nil,
                                                 leading: 15, trailing: page == .export ? Style.edge : 15))
                        .disabled(!library.canShow(page)).help(page.help)
                }
            }
        }
        // The native buttons stay put. Keep Export level with the panels, but let the bar reach both window edges.
        .padding(.leading, Self.inset)
        .padding(.trailing, appearance.frame.edge)
        .frame(height: Self.height)
        .overlay {
            Group {
                if onWall, !empty {
                    Text("Projects").font(.system(size: Style.heading, weight: .semibold))
                        .foregroundStyle(window == .inactive ? Color.restInk : .ink).accessibilityAddTraits(.isHeader)
                } else if !empty, let wait = projects.library?.waitingForDrive {
                    Label(wait, systemImage: "externaldrive")
                        .font(.system(size: Style.heading, weight: .medium)).foregroundStyle(Color.warning)
                        .lineLimit(1).truncationMode(.middle).frame(maxWidth: width * 0.33).help(wait)
                } else {
                    // On the line that the words beside it stand on.
                    Text(" ").font(.system(size: Style.heading)).overlay(alignment: .centerFirstTextBaseline) {
                        Wordmark(height: 10).foregroundStyle(window == .inactive ? Color.disabledInk : appearance.caption)
                    }.accessibilityHidden(true)
                }
            }.allowsHitTesting(false)
        }
        .background {
            WindowGrip().overlay(alignment: .bottom) {
                if appearance == .dark { Hairline().allowsHitTesting(false) }
            }
        }
        // In Islands a straight title bar, not another card.
        .modifier(PanelSurface(appearance: appearance, kind: appearance == .islands ? .bar : .panel))
    }

    private var project: some View {
        // Only a dialogue that needs an answer dims the name.
        let dimmed = !onWall && projects.library?.canShow(.library) == false
        return Button { if onWall { projects.closeWall() } else { projects.showWall() } } label: {
            HStack(spacing: 7) {
                Image(systemName: onWall ? "chevron.left" : "square.grid.2x2").frame(width: 16)
                ProjectName(name: projects.title, dimmed: dimmed)
            }.font(.system(size: Style.body, weight: .medium))
        }
        .buttonStyle(TopBarStyle(dimmed: dimmed, leading: 6, trailing: 6))
        .disabled(onWall ? projects.opening : !projects.canShowWall)
        .help(onWall ? "Back to \(projects.title) (Esc)" : "\(projects.title)\nProjects (⇧⌘O)")
        .accessibilityLabel(onWall ? "Back to \(projects.title)" : "\(projects.title), show projects")
    }
}

private struct ProjectName: View {
    let name: String
    let dimmed: Bool
    @Environment(\.controlActiveState) private var window

    var body: some View {
        Text(name).font(.system(size: Style.heading, weight: .semibold)).lineLimit(1).truncationMode(.tail)
            .foregroundStyle(dimmed ? Color.disabledInk : window == .inactive ? .restInk : .ink)
    }
}

private struct TopBarStyle: ButtonStyle {
    @Environment(\.workspaceAppearance) private var appearance
    var active = false
    /// Fills the line under a word that isn't active.
    var progress: Double?
    /// Nil follows whether it can be clicked.
    var dimmed: Bool?
    let leading: CGFloat, trailing: CGFloat
    @Environment(\.isEnabled) private var enabled
    @Environment(\.isFocused) private var focused
    @Environment(\.controlActiveState) private var window
    @ViewState private var hovering = false

    func makeBody(configuration: Configuration) -> some View {
        let away = window == .inactive
        configuration.label
            .foregroundStyle(active ? (away ? Color.restInk : .active) : dimmed ?? !enabled ? .disabledInk : enabled && hovering ? .ink : .restInk)
            .frame(height: TopBar.height)
            .overlay(alignment: .bottom) {
                if active && appearance == .dark { Rectangle().fill(away ? Color.quietInk : .activeFill).frame(height: 2) }
                else if !active, let progress { Rectangle().fill(Color.quietInk).frame(height: 2).scaleEffect(x: progress, anchor: .leading) }
            }
            .background {
                if active && appearance != .dark {
                    RoundedRectangle(cornerRadius: Style.plateRadius, style: .continuous)
                        .fill(appearance.selectedKey).frame(height: 24).padding(.horizontal, -8)
                } else {
                    Color.clear.chip(!enabled ? .clear : configuration.isPressed ? .controlPressed : hovering ? .control : .clear)
                        .frame(height: 24).padding(.horizontal, -Style.bleed)
                }
            }
            // Lower than the key, so that it leaves the line under the word alone.
            .overlay { Color.clear.frame(height: 20).padding(.horizontal, -Style.bleed + 3).focusRing(focused && enabled) }
            .padding(.leading, leading).padding(.trailing, trailing)
            .contentShape(Rectangle()).onHover { hovering = $0 }
            .accessibilityAddTraits(active ? .isSelected : [])
    }
}

/// Empty space in the top bar. It moves the window, and a double-click does what System Settings says.
struct WindowGrip: NSViewRepresentable {
    @MainActor static var setting = { UserDefaults.standard.string(forKey: "AppleActionOnDoubleClick") }

    final class Grip: NSView {
        override var mouseDownCanMoveWindow: Bool { false }
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
        // We act on the press. After a title bar rebuild AppKit acts again if the release reaches the frame.
        override func mouseUp(with event: NSEvent) {}
        override func mouseDown(with event: NSEvent) {
            guard event.clickCount == 2 else {
                if event.clickCount == 1 { window?.performDrag(with: event) }
                return
            }
            switch WindowGrip.setting() {
            case "None": break
            case "Minimize": window?.performMiniaturize(nil)
            default: window?.performZoom(nil)
            }
        }
    }

    func makeNSView(context: Context) -> Grip { Grip() }
    func updateNSView(_ view: Grip, context: Context) {}
}
