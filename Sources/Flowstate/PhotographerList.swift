import Grain
import SwiftUI

/// Who took the photos on a card. A wrong name is worse than a click, so nobody is chosen on their own.
struct PhotographerList: View {
    @Binding var name: String
    /// Someone new is being typed in.
    @Binding var adding: Bool
    let people: [String]
    /// The only one in the project who has used this camera.
    let regular: String?
    /// How many full rows show at once. The rest scroll.
    let rows: Int
    @FocusState.Binding var focused: Bool
    @FocusState.Binding var typing: Bool
    @ViewState private var onNew = false

    private static let row: CGFloat = 24
    private var choices: [String] { [""] + people }
    /// The photos get this one, whether clicked or typed.
    private var credit: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }
    /// Half a row says that there are more.
    private var height: CGFloat {
        let shown: CGFloat = choices.count > rows ? CGFloat(rows) + 0.5 : CGFloat(choices.count)
        return shown * Self.row
    }

    var body: some View {
        ScrollViewReader { scroll in
            VStack(spacing: 0) {
                ScrollView {
                    VStack(spacing: 0) {
                        ForEach(choices, id: \.self) { person in row(person).id(person) }
                    }
                }
                .scrollBounceBehavior(.basedOnSize)
                .frame(height: height)
                // Add and Copy each have a list, and the window can shrink.
                .onChange(of: rows, initial: true) { scroll.scrollTo(credit) }
                .focusable().focusEffectDisabled().focused($focused)
                .onKeyPress(keys: [.upArrow, .downArrow, .return, .space]) { press in
                    switch press.key {
                    case .upArrow, .downArrow: move(press.key == .upArrow ? -1 : 1, scroll)
                    default:
                        guard onNew else { return .ignored }
                        add()
                    }
                    return .handled
                }
                Hairline()
                if adding {
                    TextField("Name", text: $name).textFieldStyle(.plain).focused($typing)
                        .padding(.horizontal, 10).padding(.leading, 17).frame(height: Self.row)
                        .accessibilityLabel("Photographer")
                } else {
                    Button(action: add) { Text("Someone new…").padding(.leading, 17) }
                        .overlay { if focused && onNew { Rectangle().strokeBorder(Color.active, lineWidth: 1.5).padding(1) } }
                }
            }
            // The list has the keyboard, not a row in it.
            .buttonStyle(StudioMenuRowStyle(ring: false))
        }
        .background(Color.well).clipShape(RoundedRectangle(cornerRadius: Style.radius))
        .focusRing(focused || typing)
        .accessibilityElement(children: .contain).accessibilityLabel("Photographers")
    }

    private func row(_ person: String) -> some View {
        let chosen: Bool = person == credit, title: String = person.isEmpty ? "From the photo" : person
        let note: String? = !person.isEmpty && person == regular ? "used this camera before" : nil
        let help: String = [title, note].compactMap { $0 }.joined(separator: "\n")
        return Button { choose(person) } label: {
            HStack(spacing: 7) {
                Image(systemName: "checkmark").font(.system(size: 10, weight: .medium)).frame(width: 10).opacity(chosen ? 1 : 0)
                Text(title).lineLimit(1).truncationMode(.middle).layoutPriority(1)
                if let note {
                    Spacer(minLength: 4)
                    Text(note).font(.system(size: Style.small)).foregroundStyle(Color.quietInk).lineLimit(1)
                }
            }
        }
        .background(chosen ? Color.selected : .clear)
        .help(help)
        .accessibilityLabel(title).accessibilityValue(note ?? "")
        .accessibilityAddTraits(chosen ? .isSelected : [])
    }

    private func choose(_ person: String) {
        (adding, onNew, name) = (false, false, person)
        focused = true
    }

    private func add() {
        (adding, onNew, name) = (true, false, "")
        // The field isn't there yet.
        Task { typing = true }
    }

    private func move(_ step: Int, _ scroll: ScrollViewProxy) {
        if onNew {
            if step < 0 { onNew = false }
            return
        }
        guard let index = choices.firstIndex(of: credit) else { return choose("") }
        guard choices.indices.contains(index + step) else { onNew = step > 0; return }
        choose(choices[index + step])
        scroll.scrollTo(choices[index + step])
    }

    /// Whoever imported last, then everyone else by name.
    static func people(_ photos: [Photo], known: some Sequence<String>) -> [String] {
        func credit(_ name: String) -> String { name.trimmingCharacters(in: .whitespacesAndNewlines) }
        let last = photos.last { !credit($0.photographer).isEmpty }.map { credit($0.photographer) }
        // Sorted twice, so that two spellings of a name keep their places.
        let others = Set(known.map(credit)).subtracting(["", last ?? ""]).sorted().sorted { $0.localizedStandardCompare($1) == .orderedAscending }
        return (last.map { [$0] } ?? []) + others
    }
}
