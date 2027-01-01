import SwiftUI
import Grain

extension View {
    /// Takes the keyboard once, one turn after this is on screen, unless someone types by then. In the turn before, the photo
    /// still gives it up, and before macOS 27 that would win.
    func takesKeys(_ keyboard: WorkspaceKeys.Focus, when asked: Binding<Bool> = .constant(true), _ take: @escaping () -> Void) -> some View {
        onChange(of: asked.wrappedValue, initial: true) {
            guard asked.wrappedValue else { return }
            asked.wrappedValue = false
            DispatchQueue.main.async { if keyboard.free { take() } }
        }
    }

    /// A dialogue is as high as what's in it and never higher than the window. Then its `StudioForm` scrolls, and title and buttons stay.
    /// Without an inset its lines reach the edges.
    func dialogue(_ width: DialogueWidth, inset: CGFloat = Style.margin) -> some View { modifier(Dialogue(width: width, inset: inset)) }

    func studioOverlay<Panel: View>(presented: Bool, keepsEditor: Bool = false, cancel: @escaping () -> Void,
                                    @ViewBuilder panel: () -> Panel) -> some View {
        disabled(presented && !keepsEditor)
            .allowsHitTesting(!presented)
            .accessibilityHidden(presented)
            .overlay {
                if presented {
                    ZStack {
                        Color.black.opacity(0.55)
                            .onTapGesture(perform: cancel)
                            .accessibilityHidden(true)
                        panel()
                            .accessibilityAddTraits(.isModal)
                    }
                }
            }
    }
}

enum DialogueWidth: CGFloat {
    /// Some sentences or a few fields.
    case message = 420
    /// Fields beside each other.
    case form = 580
    /// Rows with columns.
    case table = 680
    /// Photos, and paths too long for anything else.
    case wide = 1200
}

private struct Dialogue: ViewModifier {
    let width: DialogueWidth
    let inset: CGFloat
    @ViewState private var held = DialoguePlace.Held()

    func body(content: Content) -> some View {
        DialoguePlace(held: held) {
            content.font(.system(size: Style.body)).foregroundStyle(Color.ink)
                .padding(inset).frame(maxWidth: width.rawValue)
                .modifier(PanelSurface(kind: .dialogue))
                .accessibilityElement(children: .contain).accessibilityIdentifier("dialogue")
        }
    }
}

/// Opens a dialogue in the upper part of the window, with room to grow. From then on its top edge stays, so what changes in it only moves what's below.
private struct DialoguePlace: Layout {
    final class Held { var window = CGSize.zero, top: CGFloat? }
    let held: Held
    private static let edge: CGFloat = 8

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize { proposal.replacingUnspecifiedDimensions() }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard let dialogue = subviews.first else { return }
        if held.window != bounds.size { (held.window, held.top) = (bounds.size, nil) }
        let width = max(1, bounds.width - 2 * Self.edge)
        let natural = dialogue.sizeThatFits(ProposedViewSize(width: width, height: nil))
        let top = held.top ?? max(Self.edge, min((bounds.height - natural.height) * 0.4, bounds.height * 0.2).rounded())
        held.top = top
        let height = max(1, min(natural.height, bounds.height - top - Self.edge))
        dialogue.place(at: CGPoint(x: (bounds.midX - natural.width / 2).rounded(), y: bounds.minY + top),
                       proposal: ProposedViewSize(width: width, height: height))
    }
}

@MainActor private func availableStudioSpace() -> CGSize {
    let window = NSApp.mainWindow?.sheetParent ?? NSApp.mainWindow
    let screen = (window?.screen ?? NSScreen.main)?.visibleFrame.size ?? CGSize(width: 1024, height: 768)
    let workspace = window?.contentLayoutRect.size ?? screen
    return CGSize(width: max(1, min(screen.width - 40, workspace.width - 24)),
                  height: max(1, min(screen.height - 80, workspace.height - 28)))
}

/// Use the workspace as the sizing reference. Measuring the sheet itself
/// would shrink it again every time the presentation resized.
struct StudioPresentation<Content: View>: View {
    @ViewBuilder let content: (CGSize) -> Content
    @ViewState private var space = availableStudioSpace()

    var body: some View {
        content(space)
            .onReceive(NotificationCenter.default.publisher(for: NSWindow.didResizeNotification)) { _ in
                space = availableStudioSpace()
            }
            .onReceive(NotificationCenter.default.publisher(for: NSWindow.didChangeScreenNotification)) { _ in
                space = availableStudioSpace()
            }
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.didChangeScreenParametersNotification)) { _ in
                space = availableStudioSpace()
            }
    }
}

/// The part of a dialogue that scrolls once the window has no more room for it. Until then it's as high as its content.
struct StudioForm<Content: View>: View {
    @ViewBuilder let content: () -> Content

    var body: some View {
        ContentHeight {
            ScrollView { content().frame(maxWidth: .infinity, alignment: .leading) }.scrollBounceBehavior(.basedOnSize)
        }
    }
}

/// Asks in the same pass, so a dialogue never shows for a moment at a height that it only guessed.
private struct ContentHeight: Layout {
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let content = subviews[0].sizeThatFits(ProposedViewSize(width: proposal.width, height: nil))
        return CGSize(width: proposal.width ?? content.width, height: min(content.height, proposal.height ?? .infinity))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews[0].place(at: bounds.origin, proposal: ProposedViewSize(bounds.size))
    }
}

struct StudioButtonStyle: ButtonStyle {
    var primary = false
    var primaryFill: Color = .activeFill
    var height: CGFloat = 24
    var active = false
    @Environment(\.isEnabled) private var enabled
    @Environment(\.isFocused) private var focused
    @ViewState private var hovering = false

    func makeBody(configuration: Configuration) -> some View {
        FlatButtonBody(look: ControlLook(hovering: hovering, pressed: configuration.isPressed, focused: focused, enabled: enabled, active: active),
                       primary: primary, primaryFill: primaryFill, height: height) {
            configuration.label.font(.system(size: Style.body, weight: primary ? .medium : .regular))
                .lineLimit(1).padding(.horizontal, 11)
        }.onHover { hovering = $0 }
    }
}

/// The full-width pair under each side panel.
struct PanelActionStyle: ButtonStyle {
    @Environment(\.isEnabled) private var enabled
    @Environment(\.isFocused) private var focused
    @ViewState private var hovering = false

    func makeBody(configuration: Configuration) -> some View {
        FlatButtonBody(look: ControlLook(hovering: hovering, pressed: configuration.isPressed, focused: focused, enabled: enabled), height: 26) {
            configuration.label.font(.system(size: Style.body, weight: .medium)).lineLimit(1).frame(maxWidth: .infinity)
        }.onHover { hovering = $0 }
    }
}

/// AppKit draws its own placeholder too dark to read on this background.
struct StudioField: View {
    private let placeholder: String
    @Binding private var text: String
    /// The end of a path says where it leads, so that end shows until someone types.
    private let path: Bool
    @Environment(\.isEnabled) private var enabled
    @FocusState private var focused: Bool
    @ViewState private var editing = false
    private let request: WorkspaceKeys.Typing?
    private let submit: (() -> Void)?

    init(_ placeholder: String, text: Binding<String>, path: Bool = false, request: WorkspaceKeys.Typing? = nil, submit: (() -> Void)? = nil) {
        self.request = request
        self.submit = submit
        self.placeholder = placeholder
        _text = text
        self.path = path
    }

    var body: some View {
        let active = request != nil ? editing : focused
        let resting = path && !active && !text.isEmpty
        Group {
            if let request {
                OpeningField(text: $text, editing: $editing, path: path, request: request, submit: submit)
            } else {
                TextField("", text: $text).textFieldStyle(.plain).focused($focused)
                    .font(path ? .fileName(Style.body) : .system(size: Style.body))
                    .foregroundStyle(resting ? Color.clear : enabled ? .ink : .disabledInk)
            }
        }
            .padding(.horizontal, 7).frame(height: 24).chip(.well)
            .overlay(RoundedRectangle(cornerRadius: Style.radius).strokeBorder(Color.controlEdge).allowsHitTesting(false))
            .focusRing(active)
            .overlay(alignment: .leading) {
                if resting {
                    Text(text).font(.fileName(Style.body)).foregroundStyle(enabled ? Color.ink : .disabledInk)
                        .lineLimit(1).truncationMode(.head).padding(.horizontal, 7).allowsHitTesting(false).accessibilityHidden(true)
                }
                if text.isEmpty {
                    Text(placeholder).font(.system(size: Style.body)).foregroundStyle(enabled ? Color.quietInk : .disabledInk)
                        .lineLimit(1).padding(.horizontal, 7).allowsHitTesting(false).accessibilityHidden(true)
                }
            }
            .accessibilityLabel(placeholder)
    }
}

struct StudioToggleStyle: ToggleStyle {
    @Environment(\.workspaceAppearance) private var appearance
    var mixed = false
    @Environment(\.isEnabled) private var enabled

    func makeBody(configuration: Configuration) -> some View {
        let on = mixed || configuration.isOn
        Button { configuration.isOn.toggle() } label: {
            HStack(spacing: 6) {
                Image(systemName: mixed ? "minus" : "checkmark").font(.system(size: 9, weight: .bold))
                    .foregroundStyle(enabled ? Color.active : .disabledInk).opacity(on ? 1 : 0)
                    .frame(width: 13, height: 13)
                    .chip(appearance == .shell ? Color.black.opacity(0.44) : .well)
                    .overlay(RoundedRectangle(cornerRadius: Style.radius).strokeBorder(on && enabled ? appearance.caption : .controlEdge))
                configuration.label.foregroundStyle(enabled ? Color.ink : appearance.caption)
            }.font(.system(size: Style.body)).contentShape(Rectangle())
        }
        .buttonStyle(BareButtonStyle())
        .accessibilityRepresentation {
            if mixed {
                Toggle(isOn: configuration.$isOn) { configuration.label }
                    .toggleStyle(.checkbox).accessibilityValue("Mixed")
            } else {
                Toggle(isOn: configuration.$isOn) { configuration.label }.toggleStyle(.checkbox)
            }
        }
    }
}

struct StudioPicker<T: Hashable>: View {
    let label: String
    @Binding var selection: T
    let options: [T]
    let photo: Photo.ID?
    let inline: Alignment?
    /// Whether the choice differs from the default, where that matters.
    let edited: Bool?
    let hover: ((T, Bool) -> Void)?
    let title: (T) -> String
    @Environment(\.isEnabled) private var enabled
    @ViewState private var showing = false
    @ViewState private var hovering = false
    @Environment(\.workspaceAppearance) private var appearance
    @ViewState private var cursor = 0
    @ViewState private var controlWidth: CGFloat = 0
    @FocusState private var navigating: Bool

    init(_ label: String, selection: Binding<T>, options: [T], photo: Photo.ID? = nil, inline: Alignment? = nil, edited: Bool? = nil,
         hover: ((T, Bool) -> Void)? = nil, title: @escaping (T) -> String) {
        self.label = label
        _selection = selection
        self.options = options
        self.photo = photo
        self.inline = inline
        self.edited = edited
        self.hover = hover
        self.title = title
    }

    var body: some View {
        let available = enabled && !options.isEmpty
        Button { open() } label: {
            HStack(spacing: 5) {
                Text(title(selection)).lineLimit(1).truncationMode(.middle)
                if inline == nil { Spacer(minLength: 0) }
                Image(systemName: "chevron.up.chevron.down")
                    .font(.system(size: 9, weight: .semibold)).captionInk()
            }
            .font(.system(size: Style.body))
            .foregroundStyle(!available ? Color.disabledInk : edited == true ? .active : edited == false && !hovering ? .restInk : .ink)
            .padding(.horizontal, inline == nil ? 7 : 6)
            .frame(maxWidth: .infinity, minHeight: 22, alignment: inline ?? .leading)
            .chip(!available ? .controlPressed : hovering || showing ? .controlHover : inline != nil ? .clear : .control)
            .contentShape(Rectangle())
        }
        .buttonStyle(BareButtonStyle()).disabled(options.isEmpty)
        .onHover { hovering = $0 }
        // An inline value lines up with its neighbours. Its highlight and hit area reach past it.
        .padding(.horizontal, inline == nil ? 0 : -6)
        .accessibilityLabel(label).accessibilityValue(title(selection))
        .accessibilityAdjustableAction { direction in
            guard !options.isEmpty else { return }
            let current = options.firstIndex(of: selection) ?? -1
            let next = direction == .increment ? current + 1 : current - 1
            choose(min(options.count - 1, max(0, next)))
        }
        .help(label + " · " + title(selection))
        .onKeyPress(keys: [.upArrow, .downArrow]) { _ in open(); return .handled }
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { controlWidth = $0 }
        .onChange(of: photo) { if showing { showing = false } }
        .popover(isPresented: $showing, arrowEdge: .bottom) {
            StudioPresentation { space in
                choices
                    .frame(width: min(space.width, min(340, max(210, controlWidth))),
                           height: min(space.height * 0.45, CGFloat(max(1, min(16, options.count))) * 23))
                    .padding(.vertical, 5).modifier(PanelSurface(kind: .floating)).preferredColorScheme(.dark)
            }
        }
    }

    private func open() {
        guard !options.isEmpty else { return }
        cursor = options.firstIndex(of: selection) ?? 0
        showing = true
    }

    private func choose(_ index: Int) {
        guard options.indices.contains(index) else { return }
        selection = options[index]
        showing = false
    }

    private var choices: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(options.indices, id: \.self) { i in
                        let item = options[i]
                        let selected = selection == item
                        let highlight: Color = appearance == .glow || appearance == .shell ? .mount : .selected
                        Button { choose(i) } label: {
                            HStack(spacing: 7) {
                                Image(systemName: "checkmark").font(.system(size: 10, weight: .semibold))
                                    .opacity(selected ? 1 : 0).frame(width: 13)
                                Text(title(item)).lineLimit(1).truncationMode(.middle)
                                Spacer(minLength: 1)
                            }
                            .frame(height: 23).padding(.horizontal, 7)
                            .chip(i == cursor ? highlight : .clear).padding(.horizontal, 4)
                            .contentShape(Rectangle())
                        }.buttonStyle(BareButtonStyle(ring: false)).focusable(false).id(i)
                        .onHover { inside in
                            if inside { cursor = i }
                            hover?(item, inside)
                        }
                        .onDisappear { hover?(item, false) }
                        .help(title(item)).accessibilityLabel(title(item))
                        .accessibilityAddTraits(selected ? .isSelected : [])
                    }
                }
            }
            .font(.system(size: 12))
            .focusable().focusEffectDisabled().focused($navigating)
            .onAppear {
                navigating = true
                proxy.scrollTo(cursor, anchor: .center)
            }
            .onKeyPress { key in
                switch key.key {
                case .upArrow: cursor = max(0, cursor - 1)
                case .downArrow: cursor = min(options.count - 1, cursor + 1)
                case .home: cursor = 0
                case .end: cursor = options.count - 1
                case .return, .space: choose(cursor); return .handled
                case .escape: showing = false; return .handled
                default: return .ignored
                }
                proxy.scrollTo(cursor)
                return .handled
            }
        }
    }
}

struct StudioMenuRowStyle: ButtonStyle {
    var ring = true
    @Environment(\.isFocused) private var focused
    @ViewState private var hovered = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 12))
            .foregroundStyle(configuration.role == .destructive ? Color.mountedDanger : .ink)
            .padding(.horizontal, 10).frame(maxWidth: .infinity, minHeight: 24, alignment: .leading)
            .contentShape(Rectangle())
            .background(configuration.isPressed ? Color.controlPressed : hovered ? .controlHover : .clear)
            .overlay { if ring, focused { Rectangle().strokeBorder(Color.active, lineWidth: 1.5).padding(1) } }
            .onHover { hovered = $0 }
    }
}
