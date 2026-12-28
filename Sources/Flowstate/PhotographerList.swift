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

    var body: some View {
        ScrollViewReader { scroll in
            VStack(spacing: 0) {
                ScrollView {
                    VStack(spacing: 0) {
                        ForEach(choices, id: \.self) { person in row(person).id(person) }
                    }
                }
                .scrollBounceBehavior(.basedOnSize)
                // Half a row says that there are more.
                .frame(height: choices.count > rows ? (CGFloat(rows) + 0.5) * Self.row : CGFloat(choices.count) * Self.row)
                // Add and Copy each have a list, and the window can shrink.
                .onChange(of: rows, initial: true) { scroll.scrollTo(name) }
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
        let chosen = !adding && person == name, title = person.isEmpty ? "From the photo" : person
        return Button { choose(person) } label: {
            HStack(spacing: 7) {
                Image(systemName: "checkmark").font(.system(size: 10, weight: .medium)).frame(width: 10).opacity(chosen ? 1 : 0)
                Text(title).lineLimit(1).truncationMode(.middle).layoutPriority(1)
                if !person.isEmpty, person == regular {
                    Spacer(minLength: 4)
                    Text("used this camera before").font(.system(size: Style.small)).foregroundStyle(Color.quietInk).lineLimit(1)
                }
            }
        }
        .background(chosen ? Color.selected : .clear)
        .help(title + (person.isEmpty || person != regular ? "" : "\nused this camera before"))
        .accessibilityLabel(title).accessibilityValue(person == regular ? "used this camera before" : "")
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
        guard let index = choices.firstIndex(of: adding ? "" : name) else { return choose("") }
        guard choices.indices.contains(index + step) else { onNew = step > 0; return }
        choose(choices[index + step])
        scroll.scrollTo(choices[index + step])
    }

    /// Whoever imported last, then everyone else by name.
    static func people(_ photos: [Photo], known: some Sequence<String>) -> [String] {
        let last = photos.last { !$0.photographer.isEmpty }?.photographer
        let others = Set(known).subtracting(["", last ?? ""]).sorted { $0.localizedStandardCompare($1) == .orderedAscending }
        return (last.map { [$0] } ?? []) + others
    }
}
